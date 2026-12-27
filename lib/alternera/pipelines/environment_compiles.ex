defmodule Alternera.Pipelines.EnvironmentCompiles do
  @moduledoc """
  Compiles the set a named environment that takes releases serves, so that
  its traffic runs a compiled module as the tenant's own set can
  (`Pipelines.CompilationSupervisor`).

  Every activation (`EnvironmentReleases.activate/4`, `roll_back/4`)
  starts one in the background (`after_activation/2`) while the tenant
  holds both the `environments` and `compiled_pipelines` licences, for an
  environment that runs here and has `compile_releases` on (off by
  default: it runs interpreted). Turning the setting on compiles what the
  environment runs now; turning it off (`setting_changed/3`) clears the
  compile from its activations and the tenant's lists, so its traffic runs
  interpreted at once, and a compile that finishes after that records
  nothing. The
  compile reads the environment's newest activation, marks it
  `:compiling`, and builds its set the way its interpreted set is read
  (`Engine`): each pipeline at the revision the activation names, the
  release's schemas (`{:release, release}`) and the API versions the
  activation recorded. The version is written to that activation only
  while it is still the environment's newest; a newer one has a compile of
  its own. Until then, and after a failure, the environment runs
  interpreted.

  Sets that compile the same share a version: the share key (`key/2`) is a
  hash of what the module embeds (the pipelines and their revisions, the
  release's pins, the API versions and the API definition releases the
  cutoff lets in, the matching semantics and the plugin SDK major), kept
  in the version's metadata. A compile finds a version with the same key
  first and records it without building, so QA and Prod running one
  release cost one compile, and going back reuses the version built the
  first time. A shared version the pruner deleted meanwhile is built
  again.

  Compiles of one environment run one at a time on every node
  (`:global.trans/2`). A finished compile clears the tenant's lists on
  every node (`ClearCacheAfterChange.announce/1`), so the next request
  reads the version. A failure is logged, recorded on the activation and
  raised as a notice, resolved by the environment's next good compile.

  `recover/1` compiles again what an activation's compile left undone: an
  environment never compiled (the licence came later, or the node stopped
  first), one marked `:compiling` that no compile holds, one that failed,
  and one whose version is gone or was built under other matching
  semantics or another plugin SDK major (which the engine refuses). Each
  node runs it for every tenant at boot (`recover_all/0`), and the hourly
  cleanup of each tenant runs it (`Workers.DataCleanupWorker`).
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Repo
  alias Ecto.Adapters.SQL

  @doc "Whether named environments compile their sets: both licences."
  @spec enabled?() :: boolean()
  def enabled? do
    Licensing.feature_enabled?(:environments) and
      Licensing.feature_enabled?(:compiled_pipelines)
  end

  @doc """
  Whether compiles start on their own: `enabled?/0`, unless the test suite
  turned them off (`config :alternera, environment_compiles: false`):
  a compile outliving its test would write outside the sandbox, so the
  tests call `compile/2` and `recover/1` themselves.
  """
  @spec background?() :: boolean()
  def background? do
    enabled?() and Application.get_env(:alternera, :environment_compiles, true)
  end

  @doc """
  Starts the compile of what environment `environment_id` serves now, in
  the background, when `background?/0`. Always `:ok`: the activation
  stands whatever the compile does.
  """
  @spec after_activation(String.t(), String.t()) :: :ok
  def after_activation(tenant_id, environment_id) do
    if background?() do
      case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
             compile(tenant_id, environment_id)
           end) do
        {:ok, _pid} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Environment #{environment_id} of tenant #{tenant_id} runs interpreted: its " <>
              "compile did not start: #{inspect(error)}"
          )

          :ok
      end
    else
      :ok
    end
  end

  @doc """
  Compiles what environment `environment_id` serves now and records it on
  its newest activation (see the moduledoc). `{:ok, version}`, `:none`
  before any activation, `:off` when the environment does not compile its
  releases, `:superseded` when a newer activation came while it ran (or
  the setting was turned off), or `{:error, reason}` (logged, recorded,
  noticed).
  """
  @spec compile(String.t(), String.t()) ::
          {:ok, pos_integer()} | :none | :off | :superseded | {:error, term()}
  def compile(tenant_id, environment_id) do
    :global.trans(lock(tenant_id, environment_id), fn ->
      compile_newest(tenant_id, environment_id)
    end)
  end

  defp lock(tenant_id, environment_id),
    do: {{__MODULE__, tenant_id, environment_id}, self()}

  defp compile_newest(tenant_id, environment_id) do
    case compiles?(environment_id) do
      {:ok, true} -> compile_active(tenant_id, environment_id)
      {:ok, false} -> :off
      {:error, _logged} -> failed(tenant_id, environment_id, nil, :unread)
    end
  end

  defp compile_active(tenant_id, environment_id) do
    case EnvironmentReleases.active(tenant_id, environment_id) do
      {:ok, nil} -> :none
      {:ok, active} -> compile_active(tenant_id, environment_id, active)
      :error -> failed(tenant_id, environment_id, nil, :unread)
    end
  end

  # The environment runs here and compiles its releases.
  defp compiles?(environment_id) do
    case SQL.query(
           Repo,
           "SELECT compile_releases AND location = 'local' FROM environments WHERE id = $1",
           [Ecto.UUID.dump!(environment_id)]
         ) do
      {:ok, %{rows: [[compiles?]]}} ->
        {:ok, compiles?}

      {:ok, %{rows: []}} ->
        {:ok, false}

      {:error, error} ->
        Logger.error(
          "Failed to read whether environment #{environment_id} compiles: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Follows a change of environment `environment_id`'s `compile_releases`:
  turned on, what it runs now is compiled in the background
  (`after_activation/2`); turned off, the compile is cleared from its
  activations and the tenant's lists, so it runs interpreted at once.
  Always `:ok`.
  """
  @spec setting_changed(String.t(), String.t(), boolean()) :: :ok
  def setting_changed(tenant_id, environment_id, true),
    do: after_activation(tenant_id, environment_id)

  def setting_changed(tenant_id, environment_id, false) do
    case SQL.query(
           Repo,
           "UPDATE pipeline_release_activations SET compile_state = NULL, " <>
             "compiled_version = NULL, compile_error = NULL " <>
             "WHERE environment_id = $1 AND compile_state IS NOT NULL",
           [Ecto.UUID.dump!(environment_id)]
         ) do
      {:ok, %{num_rows: 0}} ->
        :ok

      {:ok, _cleared} ->
        Logger.info(
          "Environment #{environment_id} of tenant #{tenant_id} runs interpreted: it no " <>
            "longer compiles its releases"
        )

        SystemNotifications.resolve(notice_reference(environment_id), tenant_id: tenant_id)
        ClearCacheAfterChange.announce(tenant_id)
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to clear the compile of environment #{environment_id}: #{inspect(error)}"
        )

        :ok
    end
  end

  @doc """
  Follows a change of what the tenant's migrations hold
  (`MigrationUnit.holds/1`): a compiled set was built with, or without, the
  pipeline. Each environment that compiles runs interpreted at once, and is
  compiled again in the background. Always `:ok`.
  """
  @spec follow_holds(String.t()) :: :ok
  def follow_holds(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id::text FROM environments WHERE tenant_id = $1 AND compile_releases",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        for [environment_id] <- rows, on? <- [false, true] do
          setting_changed(tenant_id, environment_id, on?)
        end

        :ok

      {:error, error} ->
        Logger.error(
          "The compiled environments of tenant #{tenant_id} were not read, and may run what a " <>
            "migration changed: #{inspect(error)}"
        )

        :ok
    end
  end

  @doc """
  Compiles again, for every tenant, each environment whose compile is
  undone (see the moduledoc): the boot task (`Alternera.Application`)
  when `background?/0`. Logs what it did; always `:ok`.
  """
  @spec recover_all() :: :ok
  def recover_all do
    case undone(nil) do
      {:ok, []} ->
        :ok

      {:ok, rows} ->
        count = recover_rows(rows)
        Logger.info("Compiled again #{count} environment set(s) left undone")

      {:error, _error} ->
        :ok
    end
  end

  @doc """
  Compiles again each environment of tenant `tenant_id` whose compile is
  undone (see the moduledoc), when `enabled?/0`: `{:ok, count}` of those
  compiled again. An environment whose compile runs now on any node is
  left to it. `{:error, reason}` (logged) when they could not be read.
  """
  @spec recover(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def recover(tenant_id) do
    if enabled?() do
      with {:ok, rows} <- undone(tenant_id), do: {:ok, recover_rows(rows)}
    else
      {:ok, 0}
    end
  end

  defp recover_rows(rows) do
    Enum.count(rows, fn {tenant_id, environment_id} ->
      recover_one(tenant_id, environment_id) == :compiled
    end)
  end

  # Only when no compile of the environment holds its lock (no retries),
  # and only while it is still undone: another node may have done it.
  defp recover_one(tenant_id, environment_id) do
    nodes = [node() | Node.list()]

    result =
      :global.trans(
        lock(tenant_id, environment_id),
        fn ->
          case undone(tenant_id, environment_id) do
            {:ok, [_row]} -> compile_newest(tenant_id, environment_id)
            _done_or_unread -> :done
          end
        end,
        nodes,
        0
      )

    case result do
      {:ok, _version} -> :compiled
      _other -> :skipped
    end
  end

  # The environments (`{tenant_id, environment_id}`) whose newest
  # activation is not compiled, or names a version that is gone or that
  # the engine refuses (`Evaluator`: other semantics or SDK major).
  defp undone(tenant_id, environment_id \\ nil) do
    case SQL.query(
           Repo,
           """
           SELECT a.tenant_id::text, a.environment_id::text FROM (
             SELECT DISTINCT ON (environment_id) tenant_id, environment_id, compile_state,
               compiled_version
             FROM pipeline_release_activations
             WHERE ($1::uuid IS NULL OR tenant_id = $1)
               AND ($2::uuid IS NULL OR environment_id = $2)
             ORDER BY environment_id, activated_at DESC) a
           JOIN environments e ON e.id = a.environment_id
             AND e.compile_releases AND e.location = 'local'
           LEFT JOIN compiled_pipeline_modules m
             ON m.tenant_id = a.tenant_id AND m.version = a.compiled_version
           WHERE a.compile_state IS DISTINCT FROM 'compiled' OR m.id IS NULL
             OR coalesce(m.metadata->>'semantics_version', '') <> $3
             OR coalesce(m.metadata->>'plugin_sdk_version', '') <> $4
           """,
           [
             tenant_id && Ecto.UUID.dump!(tenant_id),
             environment_id && Ecto.UUID.dump!(environment_id),
             to_string(Alternera.Matching.semantics_version()),
             to_string(Alternera.Plugin.sdk_version())
           ]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [tenant, environment] -> {tenant, environment} end)}

      {:error, error} ->
        Logger.error(
          "Failed to read the environment compiles left undone (tenant " <>
            "#{tenant_id || "any"}): #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp compile_active(tenant_id, environment_id, active) do
    activation_id = active.activation.id
    record(activation_id, environment_id, :compiling, nil, nil)

    # The key is read before the set and again once it is built: a migration may
    # hold, or let go, one of its pipelines meanwhile (`follow_holds/1`).
    with {:ok, key} <- key(tenant_id, active),
         {:ok, pipelines} <- set_pipelines(tenant_id, active),
         {:ok, version} <- shared_or_built(tenant_id, environment_id, active, pipelines, key),
         {:ok, version} <- still_there(tenant_id, environment_id, active, pipelines, key, version),
         {:current, {:ok, ^key}} <- {:current, key(tenant_id, active)} do
      case record(activation_id, environment_id, :compiled, version, nil) do
        :newest ->
          Logger.info(
            "Environment #{environment_id} of tenant #{tenant_id} runs compiled version #{version}"
          )

          SystemNotifications.resolve(notice_reference(environment_id), tenant_id: tenant_id)
          ClearCacheAfterChange.announce(tenant_id)
          {:ok, version}

        :superseded ->
          :superseded
      end
    else
      {:current, {:ok, _other}} -> compile_active(tenant_id, environment_id, active)
      {:current, {:error, reason}} -> failed(tenant_id, environment_id, activation_id, reason)
      {:error, reason} -> failed(tenant_id, environment_id, activation_id, reason)
    end
  end

  defp set_pipelines(tenant_id, active) do
    case EnvironmentReleases.pipelines(tenant_id, active) do
      {:ok, pipelines} -> {:ok, pipelines}
      :error -> {:error, :unread}
    end
  end

  defp shared_or_built(tenant_id, environment_id, active, pipelines, key) do
    case shared(tenant_id, key) do
      {:ok, nil} ->
        build(tenant_id, environment_id, active, pipelines, key)

      {:ok, version} ->
        Logger.info(
          "Environment #{environment_id} of tenant #{tenant_id} shares compiled version #{version}"
        )

        {:ok, version}

      {:error, error} ->
        {:error, error}
    end
  end

  defp build(tenant_id, environment_id, active, pipelines, key) do
    CompilationSupervisor.compile_set(tenant_id, pipelines,
      schemas: {:release, active.release},
      api_versions: active.release.api_versions,
      metadata: %{share_key: key, environment_id: environment_id}
    )
  end

  # A shared version the pruner deleted between `shared/2` and now is
  # built again: the environment would otherwise name a module that is
  # gone. A version is protected once recorded on an activation; one
  # deleted between this check and the record, `recover/1` builds again.
  defp still_there(tenant_id, environment_id, active, pipelines, key, version) do
    case SQL.query(
           Repo,
           "SELECT 1 FROM compiled_pipeline_modules WHERE tenant_id = $1 AND version = $2",
           [Ecto.UUID.dump!(tenant_id), version]
         ) do
      {:ok, %{rows: [_row]}} ->
        {:ok, version}

      {:ok, %{rows: []}} ->
        Logger.warning(
          "Compiled version #{version} of tenant #{tenant_id} was pruned while environment " <>
            "#{environment_id} took it; building its set again"
        )

        build(tenant_id, environment_id, active, pipelines, key)

      {:error, error} ->
        {:error, error}
    end
  end

  # The newest version that compiled the same set.
  defp shared(tenant_id, key) do
    case SQL.query(
           Repo,
           "SELECT version FROM compiled_pipeline_modules WHERE tenant_id = $1 " <>
             "AND metadata->>'share_key' = $2 ORDER BY version DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id), key]
         ) do
      {:ok, %{rows: [[version]]}} -> {:ok, version}
      {:ok, %{rows: []}} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  The share key of `active`, an environment's activation as
  `EnvironmentReleases.active/2` reads it: `{:ok, key}` or `{:error,
  reason}`. Two activations with the same key compile to the same module.
  """
  @spec key(String.t(), map()) :: {:ok, String.t()} | {:error, term()}
  def key(tenant_id, %{release: release} = active) do
    with {:ok, items} <- run_items(tenant_id, active),
         {:ok, seen} <- definition_releases_seen(tenant_id, release.api_releases_as_of) do
      term = {
        items |> Enum.map(fn {id, revision} -> {to_string(id), revision} end) |> Enum.sort(),
        sorted(release.pinned_schemas),
        sorted(release.pinned_definitions),
        sorted(release.pinned_examples),
        sorted(release.api_versions),
        seen,
        Alternera.Matching.semantics_version(),
        Alternera.Plugin.sdk_version()
      }

      {:ok, :crypto.hash(:sha256, :erlang.term_to_binary(term)) |> Base.encode16(case: :lower)}
    end
  end

  defp run_items(tenant_id, active) do
    with :error <- EnvironmentReleases.run_items(tenant_id, active), do: {:error, :unread}
  end

  defp sorted(%{} = map), do: map |> Enum.map(fn {k, v} -> {to_string(k), v} end) |> Enum.sort()
  defp sorted(other), do: other

  # Which API definition releases the cutoff lets in, as a count and the
  # newest's time: the same for two activations made with no definition
  # released between them, which then share.
  defp definition_releases_seen(tenant_id, cutoff) do
    case SQL.query(
           Repo,
           "SELECT count(*), max(inserted_at) FROM api_definition_releases " <>
             "WHERE tenant_id = $1 AND ($2::timestamptz IS NULL OR inserted_at <= $2)",
           [Ecto.UUID.dump!(tenant_id), cutoff]
         ) do
      {:ok, %{rows: [[count, newest]]}} -> {:ok, {count, newest}}
      {:error, error} -> {:error, error}
    end
  end

  # Writes the compile columns of activation `activation_id`, only while it
  # is the environment's newest: `:newest` or `:superseded`.
  defp record(activation_id, environment_id, state, version, error) do
    case SQL.query(
           Repo,
           """
           UPDATE pipeline_release_activations SET compile_state = $2,
             compiled_version = $3, compile_error = $4
           WHERE id = $1 AND id = (
             SELECT id FROM pipeline_release_activations WHERE environment_id = $5
             ORDER BY activated_at DESC LIMIT 1)
             AND EXISTS (SELECT 1 FROM environments WHERE id = $5
               AND compile_releases AND location = 'local')
           """,
           [
             Ecto.UUID.dump!(activation_id),
             Atom.to_string(state),
             version,
             error,
             Ecto.UUID.dump!(environment_id)
           ]
         ) do
      {:ok, %{num_rows: 1}} ->
        :newest

      {:ok, %{num_rows: 0}} ->
        :superseded

      {:error, error} ->
        Logger.error(
          "Failed to record the compile of activation #{activation_id}: #{inspect(error)}"
        )

        :superseded
    end
  end

  defp failed(tenant_id, environment_id, activation_id, reason) do
    message = failure_text(reason)

    Logger.error(
      "Environment #{environment_id} of tenant #{tenant_id} runs interpreted: its set did " <>
        "not compile: #{message}"
    )

    if activation_id, do: record(activation_id, environment_id, :failed, nil, message)
    # The Releases tab shows the failure (`{:pipelines_released, …}`).
    ClearCacheAfterChange.announce(tenant_id)

    SystemNotifications.upsert(
      notice_reference(environment_id),
      :warning,
      "Environment not compiled",
      "An environment's pipelines did not compile and run interpreted: #{message}",
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=releases",
      link_text: "View releases"
    )

    {:error, reason}
  end

  defp failure_text(reason) when is_binary(reason), do: reason
  defp failure_text(:unread), do: "its set could not be read"
  defp failure_text(reason), do: inspect(reason)

  @doc "The reference of the notice a failed compile of `environment_id` raises."
  @spec notice_reference(String.t()) :: String.t()
  def notice_reference(environment_id), do: "environment_compile_failed:#{environment_id}"
end
