defmodule Alternera.Pipelines.Evaluator do
  @moduledoc """
  Evaluates pipelines using either compiled modules or interpreted matching.
  Provides seamless fallback and version selection support.
  """

  require Logger

  alias Alternera.HostPattern
  alias Alternera.KeptReads
  alias Alternera.Matching
  alias Alternera.Pipelines
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.CompilationStatus
  alias Alternera.Pipelines.Private
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.Runtime
  alias Alternera.Pipelines.SimulatedCall
  alias Alternera.Pipelines.Storage
  alias Alternera.SingleFlight
  # Evaluation-mode cache timings.
  #
  # `@eval_mode_ttl_ms` is a *revalidation trigger*, not a request-path cost:
  # once an entry passes it the stale mode is served immediately and the
  # compilation-status read happens in the background. It therefore bounds
  # how long a second instance can keep using the pre-activation mode
  # (invalidation is a node-local `:ets.delete`, so on a multi-instance
  # deployment this expiry is the only thing that notices a peer's
  # activation), without that bound being paid by a request. NB: it bounds
  # the mode only — the `:host_has_pipelines` gate derived from it is dropped
  # explicitly whenever a refresh changes the mode (see `store_mode/4`).
  #
  # `@eval_mode_max_stale_ms` is the ceiling on that: an entry this old means
  # the tenant has been idle long enough that the value is not worth vouching
  # for, so the caller pays for a synchronous read. If that read FAILS the
  # stale mode is still served — a confirmed-but-old answer beats a guess.
  #
  # `@eval_mode_error_retry_ms` is the negative-cache window. A failed read
  # (DB down) is never stored as a mode, but it must not be retried on every
  # request either — the old code bounded a DB blip to one read per TTL, and
  # one read per request against a pool that is already failing is a
  # thundering herd. Within this window no request or refresh touches the DB
  # for the tenant; a stale mode keeps serving if there is one.
  @eval_mode_ttl_ms 300_000
  @eval_mode_max_stale_ms 900_000
  @eval_mode_error_retry_ms 5_000

  # A refresh that never released its slot (task brutally killed, node under
  # memory pressure) must not wedge the tenant on stale reads until
  # `@eval_mode_max_stale_ms`. Past this the slot is stealable.
  @eval_mode_refresh_lock_ms 30_000

  @doc """
  Evaluates pipelines for a request, using compiled modules when available.
  Returns {:ok, transformed_request, applied_pipelines} or {:ok, request, []} if no pipelines apply.

  Options:
    - `compiled_version_override` - Override the tenant's active pipeline version.
      nil = use tenant default, 0 = force interpreted, N = use specific compiled version.
    - `evaluation_mode` - The mode `get_evaluation_mode/2` already answered for
      this request (`Pipelines.Engine` resolves it first, to know whether it
      needs the pipeline list); resolved here when absent.
  """
  def evaluate(request, tenant_id, pipelines \\ nil, opts \\ []) do
    start_time = System.monotonic_time(:microsecond)

    mode =
      case Keyword.fetch(opts, :evaluation_mode) do
        {:ok, mode} ->
          mode

        :error ->
          get_evaluation_mode(tenant_id, Keyword.get(opts, :compiled_version_override))
      end

    # Which pipelines the request is evaluated against, the compiled module
    # or `:interpreted`, for a step that reads the methods its path allows
    # (`Pipelines.AllowedMethods`). An atom, so a request map stays
    # JSON-encodable.
    case mode do
      {:compiled, module_name, version} ->
        request = Map.put(request, :pipeline_set, module_name)
        evaluate_compiled(request, tenant_id, module_name, version, pipelines, start_time)

      :interpreted ->
        evaluate_interpreted(
          Map.put(request, :pipeline_set, :interpreted),
          tenant_id,
          pipelines,
          start_time
        )
    end
  end

  @doc """
  Gets the evaluation mode for a tenant (compiled vs interpreted).
  Returns {:compiled, module_name, version} or :interpreted.

  The result is cached per node in `:pipelines_cache`. The cache is
  **stale-while-revalidate**: an expired entry is served as-is and the
  compilation-status read that rebuilds it runs in a background task, so
  after the first request for a tenant no request pays for that read. See
  `@eval_mode_ttl_ms` for what the expiry does still bound,
  `@eval_mode_max_stale_ms` for the point at which a caller does pay, and
  `@eval_mode_error_retry_ms` for how a failing DB is kept off the request
  path.

  When `compiled_version_override` is provided:
    - nil: use tenant default (cached)
    - 0: force interpreted mode
    - N (positive integer): use specific compiled version
  """
  def get_evaluation_mode(tenant_id, compiled_version_override \\ nil)

  def get_evaluation_mode(tenant_id, nil) do
    cache_key = {tenant_id, :eval_mode}
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(:pipelines_cache, cache_key) do
      [{^cache_key, {mode, cached_at} = entry}] ->
        age = now - cached_at

        cond do
          age < @eval_mode_ttl_ms ->
            mode

          age < @eval_mode_max_stale_ms ->
            # Serve the stale mode and rebuild off the request path. `entry` is
            # handed to the refresher so it can tell whether its write is still
            # the newest one by the time the DB answers.
            schedule_eval_mode_refresh(tenant_id, cache_key, entry, now)
            mode

          true ->
            # Too old to vouch for — pay for a read, but fall back to the
            # stale mode (not a guess) if the read fails.
            sync_fetch_evaluation_mode(tenant_id, cache_key, now, mode)
        end

      _ ->
        sync_fetch_evaluation_mode(tenant_id, cache_key, now, :interpreted)
    end
  end

  def get_evaluation_mode(_tenant_id, 0), do: :interpreted

  # Per-user version pin. Never cached — the pin is already an explicit choice,
  # and `Code.ensure_loaded/1` is a code-server lookup, not a DB read. A load
  # failure here is a real answer for this request (interpreted), whatever
  # its cause; nothing is stored.
  def get_evaluation_mode(tenant_id, version) when is_integer(version) and version > 0 do
    case resolve_compiled_mode(tenant_id, version) do
      {:ok, mode} -> mode
      :error -> :interpreted
    end
  end

  @doc """
  Invalidates the cached evaluation mode and compiler options for a tenant.
  Call this when compilation status changes.
  """
  def invalidate_eval_mode_cache(tenant_id) do
    :ets.delete(:pipelines_cache, {tenant_id, :eval_mode})

    # Drop any in-flight refresh's slot and any negative-cache window too. The
    # task itself is harmless — it checks the entry it set out to replace
    # before writing (`commit_refresh/4`) and will find it gone — but leaving
    # the slot behind would block the next request from starting a refresh of
    # the entry we just invalidated, and a retry window left over from a DB
    # blip must not delay an explicit activation.
    :ets.delete(:pipelines_cache, {tenant_id, :eval_mode_refreshing})
    :ets.delete(:pipelines_cache, {tenant_id, :eval_mode_retry_after})

    Logger.debug("Invalidated evaluation mode cache for tenant #{tenant_id}")
  end

  @doc """
  Invalidates the cached evaluation mode and immediately re-primes it.

  Rebuilding the entry costs a compilation-status read; doing it here moves
  that read off the request path, so the first request after a compile or an
  activation is not the one that pays for it.

  Call this instead of `invalidate_eval_mode_cache/1` from write paths that
  change the mode, and only AFTER the transaction commits — priming from
  inside it would cache the pre-commit row.

  Priming is best-effort: any failure leaves the entry absent, which is
  correct (the next request rebuilds it) and never stale.
  """
  def refresh_eval_mode_cache(tenant_id) do
    invalidate_eval_mode_cache(tenant_id)

    try do
      get_evaluation_mode(tenant_id)
      :ok
    rescue
      error ->
        Logger.warning(
          "Failed to prime evaluation mode cache for tenant #{tenant_id}: #{inspect(error)}"
        )

        # Leave the entry absent rather than caching a guess
        invalidate_eval_mode_cache(tenant_id)
        :ok
    end
  end

  # Read the compilation status now and cache it. `fallback` is what to answer
  # when the read cannot happen or fails: the stale mode when there is one
  # (a confirmed-but-old answer), `:interpreted` when there is nothing.
  #
  # Only a *successful* read is cached as a mode. A failure opens a short
  # negative-cache window (`@eval_mode_error_retry_ms`) during which nobody
  # re-reads, so a DB outage costs one failed read per window per tenant
  # rather than one per request — and never pins the tenant to a guess for a
  # full TTL, which is what the old unconditional insert did.
  defp sync_fetch_evaluation_mode(tenant_id, cache_key, now, fallback) do
    if in_error_retry_window?(tenant_id, now) do
      fallback
    else
      case fetch_evaluation_mode(tenant_id) do
        {:ok, mode} ->
          store_mode(tenant_id, cache_key, mode, now)
          mode

        :error ->
          open_error_retry_window(tenant_id, now)
          fallback
      end
    end
  end

  # Rebuild an expired entry in the background so the request that noticed the
  # expiry does not pay for the read.
  defp schedule_eval_mode_refresh(tenant_id, cache_key, expected_entry, now) do
    lock_key = {tenant_id, :eval_mode_refreshing}

    with false <- in_error_retry_window?(tenant_id, now),
         {:ok, claim} <- claim_refresh_slot(lock_key, tenant_id) do
      start_refresh_task(tenant_id, cache_key, expected_entry, claim, now)
    end

    :ok
  end

  defp start_refresh_task(tenant_id, cache_key, expected_entry, claim, now) do
    start =
      try do
        Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
          try do
            run_eval_mode_refresh(tenant_id, cache_key, expected_entry)
          after
            SingleFlight.release(:pipelines_cache, claim)
          end
        end)
      catch
        # `start_child/2` is a GenServer.call; a supervisor that is not
        # registered (mid-restart) EXITS rather than returning an error tuple.
        # A cache refresh must never take a request down with it.
        :exit, reason -> {:error, {:exit, reason}}
      end

    case start do
      {:ok, _pid} ->
        :telemetry.execute(
          [:alternera, :pipelines, :eval_mode, :refresh_scheduled],
          %{age: now - elem(expected_entry, 1)},
          %{tenant_id: tenant_id}
        )

      {:error, reason} ->
        # Release the slot so the next request can try again instead of
        # serving stale until the lock times out.
        SingleFlight.release(:pipelines_cache, claim)

        Logger.warning(
          "Failed to start evaluation mode refresh for tenant #{tenant_id}: #{inspect(reason)}"
        )

        :telemetry.execute(
          [:alternera, :pipelines, :eval_mode, :refresh_failed],
          %{count: 1},
          %{tenant_id: tenant_id, reason: :start_failed}
        )
    end

    :ok
  end

  # Single-flight guard. Under load every concurrent request sees the same
  # expired entry; exactly one of them should turn that into a DB read.
  # The claim has no owner: the request that takes it ends at once, and the
  # refresh runs in a task started after it. A task killed before its
  # `after` leaves the claim, taken over after `@eval_mode_refresh_lock_ms`.
  # `SingleFlight` reads the row before `insert_new`, so a held slot does not
  # take `:pipelines_cache`'s write lock on every request.
  defp claim_refresh_slot(lock_key, tenant_id) do
    SingleFlight.claim(:pipelines_cache, lock_key,
      owner: nil,
      max_age_ms: @eval_mode_refresh_lock_ms,
      label: "tenant #{tenant_id}'s evaluation mode"
    )
  end

  defp run_eval_mode_refresh(tenant_id, cache_key, expected_entry) do
    case fetch_evaluation_mode(tenant_id) do
      {:ok, mode} ->
        committed =
          commit_refresh(
            tenant_id,
            cache_key,
            expected_entry,
            mode,
            System.monotonic_time(:millisecond)
          )

        :telemetry.execute(
          [:alternera, :pipelines, :eval_mode, :refreshed],
          %{committed: if(committed, do: 1, else: 0)},
          %{tenant_id: tenant_id, mode: mode}
        )

      :error ->
        # Already logged by fetch_evaluation_mode/1. Leaving the stale entry in
        # place is deliberate: it keeps serving. The retry window keeps the
        # next requests from spawning a refresh each until the DB is back.
        open_error_retry_window(tenant_id, System.monotonic_time(:millisecond))

        :telemetry.execute(
          [:alternera, :pipelines, :eval_mode, :refresh_failed],
          %{count: 1},
          %{tenant_id: tenant_id, reason: :fetch_failed}
        )
    end

    :ok
  end

  # Write the refreshed mode only if the entry we set out to refresh is still
  # the one in the table.
  #
  # An `invalidate_eval_mode_cache/1` (or the prime that follows it) landing
  # while this task was in the DB produced a value that is newer than ours by
  # construction, and it must win — otherwise a refresh started before an
  # activation would resurrect the pre-activation mode and pin it for another
  # full TTL, which is precisely the staleness this cache is supposed to bound.
  defp commit_refresh(tenant_id, cache_key, expected_entry, mode, now) do
    case :ets.lookup(:pipelines_cache, cache_key) do
      [{^cache_key, ^expected_entry}] ->
        store_mode(tenant_id, cache_key, mode, now)
        true

      _ ->
        false
    end
  end

  # The one place a confirmed mode is written. If the mode CHANGED, the
  # per-host "does any pipeline match this host" verdicts were computed from the
  # old mode (in compiled mode they are the old module's answer) and have no
  # TTL of their own — drop them, or `Pipelines.Engine.apply_pipelines/2` keeps
  # skipping pipeline evaluation for hosts the new version has pipelines for.
  defp store_mode(tenant_id, cache_key, mode, now) do
    previous =
      case :ets.lookup(:pipelines_cache, cache_key) do
        [{^cache_key, {prev, _}}] -> prev
        _ -> :none
      end

    :ets.insert(:pipelines_cache, {cache_key, {mode, now}})
    :ets.delete(:pipelines_cache, {tenant_id, :eval_mode_retry_after})

    if previous != :none and previous != mode do
      invalidate_host_pipelines_cache(tenant_id)
    end

    :ok
  end

  defp in_error_retry_window?(tenant_id, now) do
    case :ets.lookup(:pipelines_cache, {tenant_id, :eval_mode_retry_after}) do
      [{_, retry_after}] -> now < retry_after
      [] -> false
    end
  end

  defp open_error_retry_window(tenant_id, now) do
    :ets.insert(
      :pipelines_cache,
      {{tenant_id, :eval_mode_retry_after}, now + @eval_mode_error_retry_ms}
    )
  end

  # Returns `{:ok, mode}` on a definitive answer, `:error` when the
  # compilation status (or the bytecode an active version needs) could not be
  # read at all.
  #
  # The distinction matters: only `{:ok, _}` is cached. Collapsing a failed
  # read into `:interpreted` (as this used to) cached a guess, silently
  # dropping a tenant off its compiled pipelines for the whole TTL.
  @doc """
  Reads the tenant's mode ahead, and keeps the code of its compiled module and
  of its environments' (`versions`) for a start without the database, and of no
  other version.
  """
  @spec warm(String.t(), [integer()]) :: :ok
  def warm(tenant_id, versions) do
    versions =
      case get_evaluation_mode(tenant_id) do
        {:compiled, _module, version} -> Enum.uniq([version | versions])
        _interpreted -> versions
      end

    for version <- versions do
      KeptReads.have({:compiled_pipelines, tenant_id, version}, fn ->
        Storage.get_bytecode(tenant_id, version)
      end)
    end

    KeptReads.retain(:compiled_pipelines, tenant_id, Enum.map(versions, &[&1]))
  end

  defp fetch_evaluation_mode(tenant_id) do
    read = fn ->
      CompilationStatus.get_compilation_status_by_tenant(tenant_id,
        actor: Alternera.SystemActor.new(),
        tenant: tenant_id
      )
    end

    # Check compilation status for this tenant
    case KeptReads.read({:compiled_pipelines, tenant_id}, read) do
      {:ok, [%{active_version: nil} | _]} ->
        # User explicitly selected "None (Use Interpreted)"
        {:ok, :interpreted}

      {:ok, [%{active_version: version} | _]} when is_integer(version) ->
        resolve_compiled_mode(tenant_id, version)

      {:ok, []} ->
        # Tenant has never compiled — interpreted, and that is a real answer.
        {:ok, :interpreted}

      {:error, error} ->
        Logger.error(
          "Failed to read compilation status for tenant #{tenant_id}: #{inspect(error)}"
        )

        :error

      {:ok, other} ->
        # Row present but not a shape we recognise. Interpreted is the correct
        # answer (there is no version to run) and it IS an answer, so cache it —
        # but it should never happen, so say so.
        Logger.warning(
          "Unexpected compilation status shape for tenant #{tenant_id}: #{inspect(other)}"
        )

        {:ok, :interpreted}

      other ->
        Logger.error(
          "Unexpected compilation status result for tenant #{tenant_id}: #{inspect(other)}"
        )

        :error
    end
  end

  # Resolve an active version to a loaded module, loading it from the DB if it
  # is not in the code server yet.
  #
  # Two failure classes, and they must not be conflated:
  #   * the module is genuinely unusable — no row for that version
  #     (`:not_found`) or bytecode the VM refuses to load. `{:ok, :interpreted}`:
  #     a real, cacheable answer.
  #   * the bytecode could not be READ — a DB/pool error while fetching it.
  #     `:error`: not an answer, never cached, so a blip during the first
  #     request after an activation cannot pin the tenant to interpreted.
  # `Runtime.load_module/2` already logs both.
  defp resolve_compiled_mode(tenant_id, version) do
    module_name = Pipelines.Compiler.module_name_for_tenant(tenant_id, version)

    loaded =
      case Code.ensure_loaded(module_name) do
        {:module, ^module_name} -> :ok
        {:error, _} -> Runtime.load_module(tenant_id, version)
      end

    case check_semantics(loaded, tenant_id, module_name, version) do
      :ok ->
        {:ok, {:compiled, module_name, version}}

      {:error, reason} ->
        if unusable_module_reason?(reason) do
          # :stale_semantics is logged once per tenant by check_semantics/4; a
          # version pin is never cached, so warning here would log on every
          # pinned request.
          if reason != :stale_semantics do
            Logger.warning(
              "Compiled module for tenant #{tenant_id} version #{version} is unusable " <>
                "(#{inspect(reason)}); evaluating interpreted"
            )
          end

          {:ok, :interpreted}
        else
          :error
        end
    end
  end

  # A stored module outlives the code that generated it. One built under
  # other matching semantics (or before the stamp existed) would keep serving
  # the old answers, so it is refused: `:stale_semantics` is an unusable
  # reason, interpreted until the tenant recompiles. The same for one built
  # under another major of the plugin contract (`Plugin.sdk_version/0`): it
  # embeds the steps' prepared settings in that major's shape. Version pins
  # come through here too.
  defp check_semantics(:ok, tenant_id, module_name, version) do
    current = {Matching.semantics_version(), Alternera.Plugin.sdk_version()}

    stored =
      {if(function_exported?(module_name, :semantics_version, 0),
         do: module_name.semantics_version()
       ),
       if(function_exported?(module_name, :plugin_sdk_version, 0),
         do: module_name.plugin_sdk_version()
       )}

    if stored == current do
      # A current module for this tenant: a later stale one is news again.
      :ets.delete(:pipelines_cache, {tenant_id, :stale_semantics_logged})
      :ok
    else
      report_stale_semantics(tenant_id, version, stored, current)
      {:error, :stale_semantics}
    end
  end

  defp check_semantics(error, _tenant_id, _module_name, _version), do: error

  # Once per tenant per node: the flag lives in `:pipelines_cache` and is
  # dropped when a current module resolves for the tenant. Not on
  # `invalidate_eval_mode_cache/1`: one status write refreshes the mode twice
  # (the action's after_transaction and `Storage.update_compilation_status/2`),
  # which would report the same stale module twice.
  # `stored` and `current` are `{matching semantics, plugin SDK major}`; the
  # event keeps the matching version alone in `stored`/`current`, as it
  # always has, and adds the SDK pair.
  defp report_stale_semantics(
         tenant_id,
         version,
         {stored, stored_sdk},
         {current, current_sdk}
       ) do
    if :ets.insert_new(:pipelines_cache, {{tenant_id, :stale_semantics_logged}, true}) do
      Logger.warning(
        "Compiled pipelines for tenant #{tenant_id} version #{version} were built under " <>
          "matching semantics v#{inspect(stored)} and plugin SDK #{inspect(stored_sdk)}; " <>
          "the proxy runs v#{current} and SDK #{current_sdk}. " <>
          "Evaluating interpreted until recompiled."
      )

      :telemetry.execute(
        [:alternera, :matching, :stale_module],
        %{stored: stored, current: current, stored_sdk: stored_sdk, current_sdk: current_sdk},
        %{tenant_id: tenant_id, kind: :pipelines, version: version}
      )
    end

    :ok
  end

  # `:not_found` is Storage.get_bytecode's "no such row"; the rest are what
  # `:code.load_binary/3` returns for bytecode it will not load. Anything
  # else (an `Ash.Error`, a `DBConnection.ConnectionError`, …) is a read
  # failure.
  defp unusable_module_reason?(:not_found), do: true
  defp unusable_module_reason?(:badfile), do: true
  defp unusable_module_reason?(:not_purged), do: true
  defp unusable_module_reason?(:on_load_failure), do: true
  defp unusable_module_reason?(:sticky_directory), do: true
  defp unusable_module_reason?(:stale_semantics), do: true
  defp unusable_module_reason?(_), do: false

  # Evaluate using compiled module
  defp evaluate_compiled(request, tenant_id, module_name, version, pipelines, start_time) do
    # Whether to record executions is compiled into the module.
    record_execution = module_name.record_execution?()

    try do
      # The generated cascade runs each matched pipeline's steps between
      # matches and returns the changed request; running them here again
      # would apply them twice.
      Runner.forget_step_ran()
      module_eval_start = System.monotonic_time(:microsecond)
      eval_result = module_name.evaluate_cascade(request)
      module_eval_time = System.monotonic_time(:microsecond) - module_eval_start

      case eval_result do
        nil ->
          # No pipeline matched
          evaluation_time = System.monotonic_time(:microsecond) - start_time

          log_evaluation_detailed(:compiled, tenant_id, start_time, 0, %{
            module_eval_us: module_eval_time,
            transform_us: 0,
            version: version
          })

          # Always add tracking data for exchanges
          tracked_request =
            Map.merge(request, %{
              compiled_pipelines_version: version,
              pipeline_evaluation_time_us: evaluation_time,
              pipeline_evaluation_mode: :compiled,
              record_execution: record_execution,
              directives: %{}
            })

          {:ok, tracked_request, []}

        {transformed_request, pipeline_maps} when is_list(pipeline_maps) ->
          {transformed_request, applied_pipelines} =
            Runner.finish_cascade(
              transformed_request,
              Enum.map(pipeline_maps, &normalize_compiled_pipeline/1)
            )
            |> SimulatedCall.prepare()

          evaluation_time = System.monotonic_time(:microsecond) - start_time

          log_evaluation_detailed(:compiled, tenant_id, start_time, length(pipeline_maps), %{
            module_eval_us: module_eval_time,
            transform_us: 0,
            version: version
          })

          tracked_request =
            Map.merge(transformed_request, %{
              compiled_pipelines_version: version,
              pipeline_evaluation_time_us: evaluation_time,
              pipeline_evaluation_mode: :compiled,
              record_execution: record_execution,
              directives: merged_directives(applied_pipelines)
            })

          {:ok, tracked_request, applied_pipelines}
      end
    catch
      kind, reason ->
        # A raise, a throw or an exit of the compiled module. Before any
        # step ran, the cascade is run again interpreted: `pipelines` is nil
        # for a compiled request (the engine skips the list), and
        # `evaluate_interpreted/4` then reads the engine's cache, so a module
        # that keeps failing costs one database read per cache fill, not one
        # per request. After a step ran it is not: a step may have reached
        # outside (a Request step's call, a write), and running the cascade
        # again would do that twice (until 2026-11-02 it did). The request
        # then fails closed as a crashed cascade.
        message = Runner.caught_message(kind, reason, __STACKTRACE__)

        if Runner.step_ran?() do
          Logger.error(
            "Compiled pipelines of tenant #{tenant_id} (version #{version}) failed after a " <>
              "step ran; failing the request rather than running the cascade again:\n" <>
              Exception.format(kind, reason, __STACKTRACE__)
          )

          compiled_failure(request, tenant_id, version, message, start_time)
        else
          Logger.error(
            "Compiled pipelines of tenant #{tenant_id} (version #{version}) failed before " <>
              "any step ran; running the cascade interpreted:\n" <>
              Exception.format(kind, reason, __STACKTRACE__)
          )

          request
          |> Map.put(:pipeline_set, :interpreted)
          |> evaluate_interpreted(tenant_id, pipelines, start_time)
        end
    end
  end

  defp compiled_failure(request, _tenant_id, version, message, start_time) do
    error = Error.new("crashed", "the compiled pipelines failed: #{message}", status: 500)

    tracked_request =
      Map.merge(request, %{
        pipeline_result: Runner.fail_closed_stop(error, request),
        compiled_pipelines_version: version,
        pipeline_evaluation_time_us: System.monotonic_time(:microsecond) - start_time,
        pipeline_evaluation_mode: :compiled,
        record_execution: true,
        directives: %{}
      })

    {:ok, tracked_request, []}
  end

  # Evaluate using interpreted pipelines
  # Note: The fast path for "no pipelines for host" is now handled at a higher level
  # (in Pipelines.Engine.apply_pipelines/2) using has_pipelines_for_host?/2.
  # By the time we get here, we know there ARE pipelines that could match this host.
  defp evaluate_interpreted(request, tenant_id, pipelines, start_time) do
    # For interpreted mode, we always record metrics (no compiled options to check)
    # Get pipelines if not provided (measure time)
    pipelines_fetch_start = System.monotonic_time(:microsecond)
    pipelines = stored_pipelines(pipelines || get_tenant_pipelines(tenant_id), tenant_id)
    pipelines_fetch_time = System.monotonic_time(:microsecond) - pipelines_fetch_start

    # Evaluate pipelines with detailed timing
    match_start = System.monotonic_time(:microsecond)

    {transformed_request, applied_pipelines, match_time, transform_time, prepare_time} =
      apply_pipelines_with_cascade_timed(request, pipelines)

    # The matched pipelines are prepared in the cascade (`prepare_matched/1`):
    # that time is the fetch's, as it was when the whole list was prepared here.
    pipelines_fetch_time = pipelines_fetch_time + prepare_time

    total_match_time = System.monotonic_time(:microsecond) - match_start

    evaluation_time = System.monotonic_time(:microsecond) - start_time

    log_evaluation_detailed(:interpreted, tenant_id, start_time, length(applied_pipelines), %{
      pipelines_fetch_us: pipelines_fetch_time,
      pipelines_count: length(pipelines),
      match_us: match_time,
      transform_us: transform_time,
      total_match_us: total_match_time
    })

    # Add tracking data to the changed request. `directives` merges the
    # handling instructions the matched pipelines' steps returned, in
    # cascade order with the last to set a key winning (the innermost); the
    # forwarders apply them per request.
    tracked_request =
      Map.merge(transformed_request, %{
        compiled_pipelines_version: nil,
        pipeline_evaluation_time_us: evaluation_time,
        pipeline_evaluation_mode: :interpreted,
        # Always record for interpreted mode
        record_execution: true,
        directives: merged_directives(applied_pipelines)
      })

    {:ok, tracked_request, applied_pipelines}
  end

  @doc """
  The cascade alone over `pipelines` as given (stored form, or prepared
  as the engine holds them), with no evaluation mode, timing, logging or
  telemetry: a pipeline test run's request side (spec 067,
  `Pipelines.TestRun`). `{request, applied}` as `Runner.finish_cascade/2`
  leaves them.
  """
  @spec run_cascade(map(), String.t(), [map()]) :: {map(), [map()]}
  def run_cascade(request, tenant_id, pipelines) do
    {request, applied, _timings} = run_cascade_timed(request, tenant_id, pipelines)
    {request, applied}
  end

  @doc """
  `run_cascade/3` with its time split as the cascade measures it, in
  microseconds: `match_us` matching every pipeline it tried, `prepare_us`
  preparing the ones that matched, `transform_us` running their request
  side (the matched pipelines' steps up to the pivot).
  """
  @spec run_cascade_timed(map(), String.t(), [map()]) ::
          {map(), [map()],
           %{
             match_us: non_neg_integer(),
             prepare_us: non_neg_integer(),
             transform_us: non_neg_integer()
           }}
  def run_cascade_timed(request, tenant_id, pipelines) do
    {request, applied, match_us, transform_us, prepare_us} =
      apply_pipelines_with_cascade_timed(request, stored_pipelines(pipelines, tenant_id))

    {request, applied, %{match_us: match_us, prepare_us: prepare_us, transform_us: transform_us}}
  end

  defp merged_directives(applied_pipelines),
    do: applied_pipelines |> Enum.map(&Map.get(&1, :directives, %{})) |> Runner.merge_directives()

  # Pipelines from the engine's cache arrive with prepared steps; a list
  # read here, or handed in by a caller, holds them as stored. They are
  # prepared only when they match (`prepare_matched/1`): matching reads the
  # stored host pattern and conditions alone, and preparing a tenant's
  # every pipeline (its scripts parsed, its API definitions compiled, its
  # registry schemas read) for the two or three a request reaches is most
  # of a pipeline test run's time.
  #
  # The engine's cached list is already plain maps naming their tenant, and
  # it is handed on as it is: mapping it built a new list of the tenant's
  # every pipeline for each request.
  defp stored_pipelines(pipelines, tenant_id) do
    if Enum.all?(pipelines, &stored?/1),
      do: pipelines,
      else: Enum.map(pipelines, &(&1 |> plain_map() |> CallTargets.with_tenant_id(tenant_id)))
  end

  defp stored?(%{__struct__: _}), do: false
  defp stored?(%{tenant_id: tenant_id}) when is_binary(tenant_id), do: true
  defp stored?(_pipeline), do: false

  # The engine stores its list in priority order (`Engine.read_now/1`); a
  # list from anywhere else is sorted here. The check is one pass that
  # builds nothing.
  defp by_priority(pipelines) do
    if sorted_by_priority?(pipelines),
      do: pipelines,
      else: Enum.sort_by(pipelines, & &1.priority)
  end

  defp sorted_by_priority?([%{priority: a} | [%{priority: b} | _] = rest]),
    do: a <= b and sorted_by_priority?(rest)

  defp sorted_by_priority?(_one_or_none), do: true

  defp prepare_matched(pipeline) do
    Runner.prepare_pipeline(pipeline, %{
      tenant_id: pipeline.tenant_id,
      pipeline_id: Map.get(pipeline, :id),
      pipeline_name: Map.get(pipeline, :name)
    })
  end

  defp plain_map(%{__struct__: _} = struct), do: Map.from_struct(struct)
  defp plain_map(map), do: map

  # Apply pipelines with cascade support and timing information
  defp apply_pipelines_with_cascade_timed(request, pipelines) do
    sorted_pipelines = by_priority(pipelines)

    # Apply pipelines one by one, outer to inner, while their flows continue.
    # Times are native units until the end. A search is the stretch of
    # matching since the last match (or the start): the pipelines tried and
    # passed over on the way, which a matched pipeline records as its
    # `match_ns` with its own (the compiled cascade records the same span,
    # `Pipelines.Compiler`). The clock is read where a search starts and
    # where it ends, at a match or at the end of the list, not around every
    # pipeline tried: a tenant of 27 pipelines read it 54 times a request.
    # `prepare` is the time spent preparing the matched pipelines, kept out
    # of the transform time.
    #
    # The request's host and port are read once per search
    # (`Matcher.request_target/1`): a matched pipeline's steps may change
    # them, so the next search reads them again.
    search_start = System.monotonic_time()
    start = {{request, []}, 0, 0, search_start, 0, Pipelines.Matcher.request_target(request)}

    {result, match_time, transform_time, _search_start, prepare_time, _target} =
      Enum.reduce_while(sorted_pipelines, start, fn pipeline, acc ->
        {{acc_request, acc_pipelines}, acc_match, acc_transform, search_start, acc_prepare,
         target} = acc

        if Pipelines.Matcher.matches?(pipeline, acc_request, target) do
          # Prepared now that it matched (`stored_pipelines/2`), then its
          # request side run (each measured).
          prepare_start = System.monotonic_time()
          searching = prepare_start - search_start
          prepared = prepare_matched(pipeline)
          transform_start = System.monotonic_time()
          prepare_duration = transform_start - prepare_start

          {transformed, applied, continue?} = Runner.cascade_step(prepared, acc_request)
          next_search_start = System.monotonic_time()
          transform_duration = next_search_start - transform_start

          applied =
            Map.put(applied, :match_ns, System.convert_time_unit(searching, :native, :nanosecond))

          # Newest first; reversed once when the cascade ends.
          applied_pipelines = [applied | acc_pipelines]

          acc =
            {{transformed, applied_pipelines}, acc_match + searching,
             acc_transform + transform_duration, next_search_start,
             acc_prepare + prepare_duration,
             if(continue?, do: Pipelines.Matcher.request_target(transformed), else: target)}

          # A pipeline whose flow has Upstream or no pivot, or whose steps
          # answered or failed, ends the cascade; one whose flow reaches its
          # Continue hands the changed request on.
          if continue?, do: {:cont, acc}, else: {:halt, {:halted, acc}}
        else
          # Pipeline doesn't match, continue to next
          {:cont, acc}
        end
      end)
      |> case do
        # Ended on a match: no search is open.
        {:halted, acc} ->
          acc

        # Ran off the end of the list: the search since the last match (or
        # the start) is match time too.
        {result, acc_match, acc_transform, search_start, acc_prepare, target} ->
          {result, acc_match + (System.monotonic_time() - search_start), acc_transform,
           search_start, acc_prepare, target}
      end

    {transformed, applied} = result

    {transformed, applied} =
      transformed
      |> Runner.finish_cascade(:lists.reverse(applied))
      |> SimulatedCall.prepare()

    {transformed, applied, System.convert_time_unit(match_time, :native, :microsecond),
     System.convert_time_unit(transform_time, :native, :microsecond),
     System.convert_time_unit(prepare_time, :native, :microsecond)}
  end

  # A compiled pipeline payload in the shape interpreted evaluation produces,
  # so everything downstream reads one shape: id, name, priority, the
  # prepared flow and On error, the directives, step outcomes and result the cascade
  # recorded, and whether the pipeline reads the request body
  # (`Pipelines.BodyMatch.body_conditions?/1`).
  #
  # `Pipelines.Compiler` emits the payload in that shape, defaults included,
  # so it passes through. A module compiled before it did carries
  # `pipeline_id`/`pipeline_name` and may lack the cascade's fields; that
  # payload is rebuilt until the tenant recompiles.
  defp normalize_compiled_pipeline(%{id: _, step_outcomes: _} = pipeline_map), do: pipeline_map

  defp normalize_compiled_pipeline(pipeline_map) when is_map(pipeline_map) do
    %{
      id: get_pipeline_field(pipeline_map, :pipeline_id),
      # An older payload predates revisions: its executions record none.
      revision: get_pipeline_field(pipeline_map, :revision),
      name: get_pipeline_field(pipeline_map, :pipeline_name),
      tenant_id: get_pipeline_field(pipeline_map, :tenant_id),
      priority: get_pipeline_field(pipeline_map, :priority, 100),
      flow: get_pipeline_field(pipeline_map, :flow, %{request: [], pivot: nil, response: []}),
      on_error: get_pipeline_field(pipeline_map, :on_error, %{request: [], response: []}),
      deadline_ms: get_pipeline_field(pipeline_map, :deadline_ms),
      body_max_bytes: get_pipeline_field(pipeline_map, :body_max_bytes),
      over_limit: get_pipeline_field(pipeline_map, :over_limit, "refuse"),
      failure_log_level: get_pipeline_field(pipeline_map, :failure_log_level, "debug"),
      request_body_index: get_pipeline_field(pipeline_map, :request_body_index, "auto"),
      response_body_index: get_pipeline_field(pipeline_map, :response_body_index, "auto"),
      # An older payload has no access block: anyone, until the tenant recompiles.
      access_groups: get_pipeline_field(pipeline_map, :access_groups, []),
      access_clients: get_pipeline_field(pipeline_map, :access_clients, []),
      access_scopes: get_pipeline_field(pipeline_map, :access_scopes, []),
      directives: get_pipeline_field(pipeline_map, :directives, %{}),
      step_outcomes: get_pipeline_field(pipeline_map, :step_outcomes, []),
      result: get_pipeline_field(pipeline_map, :result),
      body_conditions: get_pipeline_field(pipeline_map, :body_conditions, false),
      # Spec 059 Q10, spec 063: an older payload has no inner parameters and fills
      # none, so none is checked or read until the tenant recompiles.
      inner_parameters: get_pipeline_field(pipeline_map, :inner_parameters, []),
      outer_fills: get_pipeline_field(pipeline_map, :outer_fills, []),
      # Spec 063: the context it declares, which its steps may write.
      context: get_pipeline_field(pipeline_map, :context, []),
      # Spec 062: the version its cache containers' own entries are kept
      # under (`Runner.prepare/2`); an older payload has no containers.
      cache_version: get_pipeline_field(pipeline_map, :cache_version),
      # Whether a flow side has a step that takes its body as a handle
      # (`Runner.handles_only?/2`); an older payload has none, and its steps
      # are walked for it.
      handle_steps: get_pipeline_field(pipeline_map, :handle_steps)
    }
  end

  defp normalize_compiled_pipeline(nil), do: nil

  # Helper to get field from map supporting both atom and string keys
  defp get_pipeline_field(map, atom_key, default \\ nil) do
    map[atom_key] || map[Atom.to_string(atom_key)] || default
  end

  # The tenant's enabled pipelines, prepared, from the engine's cache
  # (`Pipelines.Engine.tenant_pipelines/1` fills it on a miss and logs a
  # read that fails). A caller that hands no list in — a compiled request
  # falling back to the interpreter, a test — used to read the database
  # here on every call.
  defp get_tenant_pipelines(tenant_id), do: Pipelines.Engine.tenant_pipelines(tenant_id)

  # Log evaluation metrics with detailed breakdown
  defp log_evaluation_detailed(mode, tenant_id, start_time, pipelines_matched, details) do
    duration = System.monotonic_time(:microsecond) - start_time

    # Base measurements
    measurements = %{
      duration: duration,
      pipelines_matched: pipelines_matched
    }

    # Add mode-specific detailed measurements
    measurements =
      case mode do
        :compiled ->
          measurements
          |> Map.put(:options_lookup_us, Map.get(details, :options_lookup_us, 0))
          |> Map.put(:module_eval_us, Map.get(details, :module_eval_us, 0))
          |> Map.put(:transform_us, Map.get(details, :transform_us, 0))

        :interpreted ->
          measurements
          |> Map.put(:pipelines_fetch_us, Map.get(details, :pipelines_fetch_us, 0))
          |> Map.put(:pipelines_count, Map.get(details, :pipelines_count, 0))
          |> Map.put(:match_us, Map.get(details, :match_us, 0))
          |> Map.put(:transform_us, Map.get(details, :transform_us, 0))
      end

    # Metadata
    metadata = %{tenant_id: tenant_id, mode: mode}
    metadata = if v = details[:version], do: Map.put(metadata, :version, v), else: metadata

    :telemetry.execute(
      [:alternera, :pipelines, :evaluate, mode],
      measurements,
      metadata
    )

    Logger.debug(
      "Pipeline evaluation (#{mode}) for tenant #{tenant_id}: #{pipelines_matched} pipelines matched in #{duration}µs"
    )
  end

  # Host pattern cache functions
  #
  # These functions determine if ANY enabled pipeline has a host_pattern that matches
  # a given host. This is semantically different from the old approach which cached
  # "this request didn't match" - now we cache "does any pipeline's host_pattern match?".
  #
  # This allows us to skip pipeline evaluation entirely for hosts that don't match
  # any pipeline's host_pattern, regardless of other conditions (headers, path, etc.).

  @doc """
  Checks if any enabled pipeline has a host_pattern that matches the given host.

  Returns:
  - :has_pipelines - at least one pipeline's host_pattern matches this host
  - :no_pipelines - no pipeline's host_pattern matches (safe to skip evaluation)
  - :not_cached - no host to check (a nil host); evaluate

  The answer comes from a `HostPattern.Index` over the tenant's cached
  pipeline list (`Pipelines.Engine.read_tenant_pipelines/1`), itself cached
  under `{tenant_id, :host_has_pipelines, :index}` so every invalidation
  of the per-host entries drops it too. Exact and `*.suffix` patterns are
  map lookups, and an any-host pipeline answers at once, so a per-host
  answer `{tenant_id, :host_has_pipelines, host}` (host normalised by
  `HostPattern.normalize/1`) is written only when the tenant has
  pattern-tier pipelines (a glob or a `^regex`), whose answer took a regex
  scan.

  In compiled mode the compiled module's `has_pipelines_for_host?/1`
  answers on every request and nothing is cached: the restricted Host
  field leaves only exact, `*.suffix` and any-host patterns, which the
  module compares in less time than an ETS lookup of a per-host verdict
  takes, without reading a shared table. A module without the function
  (compiled before it existed) falls back to the index.

  `mode` is the tenant's evaluation mode (`get_evaluation_mode/2`), which
  the caller has already resolved; `has_pipelines_for_host?/2` resolves it.
  """
  def has_pipelines_for_host?(tenant_id, host) when is_binary(host),
    do: has_pipelines_for_host?(tenant_id, host, get_evaluation_mode(tenant_id))

  def has_pipelines_for_host?(_tenant_id, _host), do: :not_cached

  def has_pipelines_for_host?(tenant_id, host, {:compiled, module_name, _version})
      when is_binary(host) do
    if function_exported?(module_name, :has_pipelines_for_host?, 1),
      do: host_verdict(module_name.has_pipelines_for_host?(host)),
      else: cached_host_verdict(tenant_id, host)
  end

  def has_pipelines_for_host?(tenant_id, host, _mode) when is_binary(host),
    do: cached_host_verdict(tenant_id, host)

  def has_pipelines_for_host?(_tenant_id, _host, _mode), do: :not_cached

  defp host_verdict(true), do: :has_pipelines
  defp host_verdict(false), do: :no_pipelines

  defp cached_host_verdict(tenant_id, host) do
    host = HostPattern.normalize(host) || host
    cache_key = {tenant_id, :host_has_pipelines, host}

    # Check cache first
    case :ets.lookup(:pipelines_cache, cache_key) do
      [{^cache_key, true}] ->
        :has_pipelines

      [{^cache_key, false}] ->
        :no_pipelines

      [] ->
        compute_host_pipelines(tenant_id, host, cache_key)
    end
  end

  # Compute whether any pipeline matches the host from the tenant's index,
  # cached only when the index had to scan regexes for it. A compiled
  # tenant gets here only with a module that has no host check of its own.
  defp compute_host_pipelines(tenant_id, host, cache_key) do
    case interpreted_host_check(tenant_id, host) do
      # The list could not be read and none was served: no verdict, the
      # request takes the direct path and the engine refuses it there.
      {:unread, _cache?} ->
        :not_cached

      {result, cache?} ->
        if cache? and claim_host_verdict_slot(tenant_id),
          do: keep_host_verdict(tenant_id, cache_key, result)

        if result, do: :has_pipelines, else: :no_pipelines
    end
  end

  # A verdict from the index stands only while the index does: a clear
  # that ran since deleted the index (with the verdicts, in one
  # `select_delete`), and a verdict written after it would outlive it.
  # Every verdict written here came from the index, whatever the tenant's
  # mode (a version pin to interpreted, a compiled module without a host
  # check), so none is exempt.
  defp keep_host_verdict(tenant_id, cache_key, result) do
    :ets.insert(:pipelines_cache, {cache_key, result})

    if :ets.lookup(:pipelines_cache, {tenant_id, :host_has_pipelines, :index}) == [],
      do: :ets.delete_object(:pipelines_cache, {cache_key, result})
  end

  # The per-host verdicts are keyed by the host the client asked for, and a
  # forward proxy sees as many hosts as its clients visit: without a bound
  # the entries grew with every new host until the tenant's next pipeline
  # write, and every invalidation scanned them all. A tenant keeps at most
  # @max_host_verdicts of them; past that the answer is still computed, and
  # still right, it is just not written down. The count lives under the same
  # `{tenant_id, :host_has_pipelines, _}` shape as the verdicts, so the one
  # `select_delete` that drops them resets it. Two requests for the same new
  # host both count: the counter bounds the writes, not the distinct hosts.
  @max_host_verdicts 10_000

  @doc false
  def max_host_verdicts, do: @max_host_verdicts

  defp claim_host_verdict_slot(tenant_id) do
    key = {tenant_id, :host_has_pipelines, :count}

    # A read first: past the bound every new host would otherwise still take
    # the table's write lock to count itself.
    case :ets.lookup(:pipelines_cache, key) do
      [{^key, count}] when count >= @max_host_verdicts -> false
      _under -> :ets.update_counter(:pipelines_cache, key, {2, 1}, {key, 0}) <= @max_host_verdicts
    end
  end

  # Cached only from an index that was kept (`keep_host_index/4`).
  defp interpreted_host_check(tenant_id, host) do
    case host_index(tenant_id) do
      :unread ->
        {:unread, false}

      {index, kept?} ->
        {check_pipelines_for_host_interpreted(index, host),
         kept? and HostPattern.Index.pattern_tier?(index)}
    end
  end

  defp check_pipelines_for_host_interpreted(index, host),
    do: HostPattern.Index.any_for?(index, host)

  # The tenant's host index, built from the pipeline list the engine
  # caches (no database read of its own) and kept beside the per-host
  # entries, under a key the same invalidation removes.
  defp host_index(tenant_id) do
    key = {tenant_id, :host_has_pipelines, :index}

    case :ets.lookup(:pipelines_cache, key) do
      [{^key, index}] ->
        {index, true}

      [] ->
        case Pipelines.Engine.read_tenant_pipelines(tenant_id) do
          :unread ->
            :unread

          {:ok, pipelines} ->
            index =
              pipelines
              # A private pipeline matches no host (`Pipelines.Private`).
              |> Enum.reject(&Private.private?/1)
              # The id, not the pipeline: the index is copied out of ETS on
              # every lookup.
              |> Enum.map(&{&1[:host_pattern], &1[:id]})
              |> Enum.reject(fn {pattern, _pipeline} -> is_nil(pattern) end)
              |> HostPattern.Index.build()

            {index, keep_host_index(tenant_id, key, index, pipelines)}
        end
    end
  end

  # Kept only when it was built from the list the cache holds, and that is
  # still the cached one once the index is in: a list built for this
  # request alone (a waiter's, or one a builder withdrew because a save came
  # while it read, `Engine`) may predate the save, and an index from it
  # would skip a pipeline the save added until the tenant's next write. A
  # list read from the cache is the same term (`===` returns at once); the
  # builder's own is compared in full, once per rebuild.
  # `Pipelines.Cache.clear/2` deletes the list's row before the index, so a
  # clear that comes after the check still removes the index.
  @doc false
  def keep_host_index(tenant_id, key, index, pipelines) do
    row = :ets.lookup(:pipelines_cache, {tenant_id, :pipelines})

    if row != [] and Pipelines.Engine.cached_pipelines(tenant_id) === pipelines do
      :ets.insert(:pipelines_cache, {key, index})

      if :ets.lookup(:pipelines_cache, {tenant_id, :pipelines}) == row do
        true
      else
        :ets.delete_object(:pipelines_cache, {key, index})
        false
      end
    else
      false
    end
  end

  @doc """
  Invalidates the host pattern cache for a tenant.
  Call this when pipelines change for the tenant.
  """
  def invalidate_host_pipelines_cache(tenant_id) do
    # Delete all host_has_pipelines entries for this tenant
    match_spec = [
      {{{:"$1", :host_has_pipelines, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
    ]

    deleted = :ets.select_delete(:pipelines_cache, match_spec)
    Logger.debug("Invalidated #{deleted} host pipelines cache entries for tenant #{tenant_id}")
    :ok
  end

  # Keep the old function name as an alias for backward compatibility during transition
  @doc false
  def invalidate_host_no_match_cache(tenant_id) do
    invalidate_host_pipelines_cache(tenant_id)
  end

  @doc """
  Whether a tenant's compiled pipelines record exchanges: their
  `record_exchanges` compiler option, true unless it is off. Interpreted
  pipelines always record, and so does a version whose options cannot be
  read.
  """
  @spec record_exchanges?(binary()) :: boolean()
  def record_exchanges?(tenant_id) do
    # First check what evaluation mode we're in
    case get_evaluation_mode(tenant_id) do
      {:compiled, _module_name, version} ->
        # We're using compiled pipelines, check the compiler options
        case get_compiler_options_for_version(tenant_id, version) do
          {:ok, options} ->
            # Record exchanges by default in compiled mode, unless explicitly disabled
            result =
              case Map.fetch(options, "record_exchanges") do
                {:ok, val} -> !!val
                :error -> !!Map.get(options, :record_exchanges, true)
              end

            Logger.debug(
              "[should_record_exchange] compiled mode: tenant=#{tenant_id} version=#{version} options=#{inspect(options)} result=#{result}"
            )

            result

          error ->
            Logger.warning(
              "[should_record_exchange] failed to get options: tenant=#{tenant_id} version=#{version} error=#{inspect(error)}"
            )

            # Default to recording if we can't get options
            true
        end

      :interpreted ->
        # For interpreted mode, always record
        true
    end
  end

  defp get_compiler_options_for_version(tenant_id, version) do
    case Storage.get_module(tenant_id, version) do
      {:ok, module_data} when is_map(module_data.metadata) ->
        Logger.debug(
          "[get_compiler_options] metadata=#{inspect(module_data.metadata)} metadata_keys=#{inspect(Map.keys(module_data.metadata))}"
        )

        # Handle both string and atom keys
        options =
          Map.get(module_data.metadata, "compiler_options") ||
            Map.get(module_data.metadata, :compiler_options, %{})

        Logger.debug("[get_compiler_options] resolved options=#{inspect(options)}")

        {:ok, options}

      {:ok, module_data} ->
        Logger.warning(
          "[get_compiler_options] metadata not a map: #{inspect(module_data.metadata)}"
        )

        {:error, :invalid_metadata}

      error ->
        Logger.warning("[get_compiler_options] Storage.get_module error: #{inspect(error)}")
        {:error, :not_found}
    end
  end
end
