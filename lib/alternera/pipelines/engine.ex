defmodule Alternera.Pipelines.Engine do
  @moduledoc """
  Evaluates pipelines for incoming proxy requests and writes their
  execution rows. Evaluation runs in the caller's process; the GenServer
  only invalidates the pipeline cache on pipeline changes and keeps statistics.
  """

  use GenServer
  require Logger

  alias Alternera.HttpUtils
  alias Alternera.KeptReads
  alias Alternera.Pipelines
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.Cache
  alias Alternera.Pipelines.CalledExecutions
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.ReadFailures
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.SimulatedCall
  alias Alternera.Pipelines.StepOutcomes
  alias Alternera.Pipelines.StepVars
  alias Alternera.Pipelines.Store.Scope
  alias Alternera.Pipelines.VariableReaders
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Proxy.ClientGroups
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingTasks
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.Proxy.SiteCache
  alias Alternera.SingleFlight
  alias Alternera.TenantFeatures
  alias Alternera.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  # Default server name
  @default_server __MODULE__

  # Process dictionary key for test isolation
  @pdict_server_key :pipelines_engine_server

  # The engine's statistics live in a `:counters` array reached through
  # `:persistent_term`, not in the GenServer's state: the request path used
  # to send the GenServer two casts per request (a cache hit or miss, a
  # request processed), which made one process's mailbox the serialisation
  # point of every request with candidate pipelines. A `:counters.add/3` is
  # a lock-free write from the request's own process. The array is created
  # once (`Pipelines.Cache.start/0` at boot, `init/1` as a fallback) and
  # shared by every engine instance, test instances included.
  @stats_key {__MODULE__, :stats}
  @stat_index %{
    requests_processed: 1,
    pipelines_applied: 2,
    cache_hits: 3,
    cache_misses: 4,
    errors: 5
  }

  # What `served/1` calls a request that runs drafts, or what is saved, in a
  # space of its own.
  @drafted [:request_draft, :open_draft, :saved_call]

  # The sets that are laid over another: those, and an environment's without
  # one pipeline.
  @overlays [:without_pipeline | @drafted]

  # Client API

  @doc """
  The process-dictionary entries that point a test process at its own
  engine instance, for a process that runs the engine on its behalf (the
  HTTP/2 codec's decision task): `[]` outside such a test.
  """
  @spec instance_pdict_entries() :: [{atom(), term()}]
  def instance_pdict_entries do
    for key <- [@pdict_server_key], value = Process.get(key), do: {key, value}
  end

  @doc """
  How this process reaches its engine: the registered name of the
  application-wide singleton, or — inside a test that called
  `start_test_instance/1` — the pid of that test's own instance. Either is a
  valid `GenServer` destination.
  """
  def server_name do
    Process.get(@pdict_server_key, @default_server)
  end

  @doc """
  Starts a test-specific instance of the Pipelines.Engine.

  This creates an isolated GenServer instance for async tests, using the shared
  ETS tables (which use tenant-scoped keys) but with its own process and state.

  The caller's process dictionary is updated to use this instance for all
  subsequent calls to server_name/0.

  ## Example

      setup do
        {:ok, pid} = Pipelines.Engine.start_test_instance(self())
        on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
        :ok
      end
  """
  def start_test_instance(test_pid) when is_pid(test_pid) do
    # Started WITHOUT a registered name — the pid is the identity. A hashed
    # per-test name minted an atom per test and could collide with a live
    # instance, failing the setup with `{:error, {:already_started, _}}`.
    result = GenServer.start_link(__MODULE__, test_mode: true, test_pid: test_pid)

    case result do
      {:ok, gen_server_pid} ->
        # Point the calling process at this instance for every later
        # server_name/0, and let the instance reach the test's sandbox.
        Process.put(@pdict_server_key, gen_server_pid)

        try do
          Sandbox.allow(Alternera.Repo, test_pid, gen_server_pid)
          Sandbox.allow(Alternera.TrafficRepo, test_pid, gen_server_pid)
        rescue
          _ -> :ok
        end

      _ ->
        :ok
    end

    result
  end

  @doc """
  Starts the pipeline engine.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Applies pipelines to a request for a given tenant, in the caller's
  process. Returns `{:ok, request, applied_pipelines}`; `applied_pipelines` is `[]`
  when nothing matched.

  Fast path: checks if any pipeline's host_pattern matches this host before evaluating.
  This avoids pipeline evaluation for hosts that don't match any pipeline's host_pattern.
  """
  def apply_pipelines(request, tenant_id, opts \\ []) do
    # `:api_access` is `apply_served/3`'s decision alone: one the request
    # arrives with, from wherever, is dropped on either path.
    request = Map.delete(request, :api_access)

    if Keyword.has_key?(opts, :candidate_pipelines) do
      steps_possible!(opts)
      apply_given(request, tenant_id, opts)
    else
      apply_served(request, tenant_id, opts)
    end
    |> prepare_unmatched(tenant_id, opts)
    |> with_environment_settings()
  end

  # A simulated call no pipeline matched is prepared all the same
  # (`Pipelines.SimulatedCall`): its pipeline runs alone. Not with the
  # tenant's pipelines off: the run it is of ends at its next check.
  defp prepare_unmatched({:ok, tracked, []} = none, tenant_id, opts) do
    prepared = not is_map_key(tracked, :pipeline_result) and SimulatedCall.pipeline(tracked)

    if prepared && not TenantFeatures.off?(tenant_id, :pipelines) do
      steps_possible!(opts)
      started = System.monotonic_time(:microsecond)
      input = with_targets(tracked, tenant_id)
      {request, applied} = Runner.prepare_call(input, [], prepared)
      took = System.monotonic_time(:microsecond) - started
      {request, applied} = with_execution_data(request, applied, tracked, tenant_id, took)
      {:ok, request, applied}
    else
      none
    end
  end

  defp prepare_unmatched(applied, _tenant_id, _opts), do: applied

  # Without its environment's set a Call step finds no callee and fails.
  defp with_targets(request, tenant_id) do
    case with_environment_targets(request, tenant_id) do
      :unread -> request
      request -> request
    end
  end

  # The settings of the environment the request runs in, beneath the
  # matched pipelines' directives, also when none matched
  # (`Pipelines.EnvironmentSettings`).
  defp with_environment_settings({:ok, tracked, applied}) do
    directives = Map.get(tracked, :directives) || %{}

    case Pipelines.EnvironmentSettings.under(directives, tracked) do
      ^directives -> {:ok, tracked, applied}
      merged -> {:ok, Map.put(tracked, :directives, merged), applied}
    end
  end

  @doc """
  The option that makes `apply_pipelines/3` stop where it would start to
  match pipelines: it then throws `no_steps_refused/0` instead, and
  returns only for a request that ends on the host check, with no
  pipeline tried and no step run.

  A codec's decision runs in a task so that a step past its timeout is
  stopped with the task (`Proxy.Streaming.PhaseTask`). A request to a
  host no pipeline names, most of a forward proxy's traffic, runs no step,
  and starting a task for it (the start, the copy of the request into the
  task and back, the task's exit) cost more than the decision itself. The
  codec asks with this option first, in its own process
  (`Pipelines.BodyMatch.decide_without_steps/4`), and starts the task only
  for a request that is refused here.
  """
  @spec no_steps_option() :: {:no_steps, true}
  def no_steps_option, do: {:no_steps, true}

  @doc "What `apply_pipelines/3` throws under `no_steps_option/0`."
  @spec no_steps_refused() :: :pipelines_may_run
  def no_steps_refused, do: :pipelines_may_run

  defp steps_possible!(opts) do
    if Keyword.get(opts, :no_steps) == true, do: throw(no_steps_refused()), else: :ok
  end

  # The caller named the pipelines (`:candidate_pipelines`, a trigger's
  # run, `Pipelines.Triggers.Run`): they run interpreted, with no host
  # check, whatever the request's host. Their Call steps find their
  # callees in the set the request's environment serves (`served_set/2`).
  # No API checks access here: the request is the trigger's own (a
  # schedule, a queue message), not a client's to one of the API's hosts,
  # and the H1 forwarder passes candidates only for such a run
  # (`pipeline_opts/1`).
  defp apply_given(request, tenant_id, opts) do
    start_time = System.monotonic_time(:microsecond)
    opts = Keyword.put(opts, :evaluation_mode, :interpreted)

    case with_environment_targets(request, tenant_id) do
      :unread -> refuse_unread(request, tenant_id, start_time)
      request -> do_apply_pipelines_direct(request, tenant_id, start_time, opts)
    end
  end

  defp with_environment_targets(%{pipeline_call_targets: _targets} = request, _tenant_id),
    do: request

  defp with_environment_targets(request, tenant_id) do
    case {served(request), Pipelines.TenantVars.environment(request)} do
      # An Async step's run that a draft started: the drafts run in it too.
      {{kind, _draft, _base} = drafted, _environment}
      when kind in @overlays ->
        with {:ok, prepared, off} <- draft_run_set(tenant_id, drafted) do
          request
          |> with_draft_store(tenant_id, drafted)
          |> Map.put(:pipeline_call_targets, draft_targets(prepared, off, tenant_id))
        end

      {_live, nil} ->
        request

      {_served, environment_id} ->
        case served_set(tenant_id, environment_id) do
          {:ok, prepared} ->
            Map.put(
              request,
              :pipeline_call_targets,
              Pipelines.Releases.call_targets(prepared, tenant_id)
            )

          # The tenant's live list, which `CallTargets.fetch/2` reads; an
          # unread set fails the callees there, as a request would.
          _default_or_unread ->
            request
        end
    end
  end

  @doc """
  The prepared pipelines environment `environment_id` of `tenant_id`
  serves (`Pipelines.EnvironmentReleases.served/1`): `{:ok, prepared}`
  for one that follows saves or has a release of its own, `:default` for
  Live (nil) and for one that serves Live's list (no release of its own
  yet, unlicensed, or deleted), and `:error` (logged) when the set could
  not be read. A trigger's run in an environment finds its pipeline here
  (`Pipelines.Triggers.Run`).
  """
  @spec served_set(String.t(), String.t() | nil) :: {:ok, [map()]} | :default | :error
  def served_set(_tenant_id, nil), do: :default

  def served_set(tenant_id, environment_id) do
    request = %{auth_info: %{environment_id: environment_id}}

    case Pipelines.EnvironmentReleases.served(request) do
      :default ->
        :default

      {:saves, id} ->
        saved_set(tenant_id, id)

      {:releases, id} ->
        case environment_set(tenant_id, id) do
          {:ok, :default} -> :default
          {:ok, %{pipelines: prepared}} -> {:ok, prepared}
          :error -> :error
        end
    end
  end

  # What the environment the request runs in serves
  # (`Pipelines.EnvironmentReleases`): the tenant's live list, what is
  # saved, or the set of the release last made live in it.
  #
  # An API that checks access (`ApiDefinition.access_check`) decides first,
  # on every request to it, whether a pipeline names its host or not
  # (`api_access/3`): a refusal stops the request with no pipeline run, a
  # grant by a scope the client holds marks it (`:api_access`), and a
  # matched pipeline's own access block then steps aside
  # (`Pipelines.Access.allows?/2`).
  #
  # With the tenant's Pipelines feature off (`TenantFeatures`) no pipeline
  # runs, and a request an access check would have decided on is refused
  # (`apply_off/3`).
  defp apply_served(request, tenant_id, opts) do
    off? = TenantFeatures.off?(tenant_id, :pipelines)

    case live_gate(request, tenant_id, off?, opts) do
      {:refuse, error} -> refuse_before_pipelines(request, error)
      :unread -> refuse_unread(request, tenant_id, System.monotonic_time(:microsecond))
      {request, blocks} -> apply_gated(request, tenant_id, off?, blocks, opts)
    end
  end

  defp apply_gated(request, tenant_id, off?, blocks, opts) do
    served = served(request)

    case api_access(request, tenant_id, served) do
      {:refuse, error} ->
        refuse_before_pipelines(request, error)

      request when off? ->
        apply_off(request, tenant_id, served)

      request ->
        case served do
          :default ->
            apply_live(request, tenant_id, opts)

          {:saves, environment_id} ->
            apply_saved(request, tenant_id, environment_id, opts)

          {:releases, environment_id} ->
            apply_environment(request, tenant_id, environment_id, opts)

          {kind, draft, base} when kind in @overlays ->
            apply_drafts(request, tenant_id, {kind, draft, base}, blocks, opts)
        end
    end
  end

  # A draft token gives its call a draft to run, never access: the call
  # first passes what the same call without the token would meet, the API
  # access and the access blocks its environment serves
  # (`EnvironmentReleases.served/1`), decided on the request as it arrived,
  # before a step of the draft runs. A refusal is the one Live gives. What
  # the draft asks for is checked after it, on its own: an API's grant on
  # one side does not make the block on the other step aside.
  #
  # Returns the request, unmarked, carrying what Live lets in
  # (`pipeline_state.live_access`), which the runner asks again for a request
  # a step of the draft changed, and the access blocks Live has, by pipeline
  # id: the draft's cascade holds each pipeline it enters to its Live block
  # too (`with_live_blocks/2`). An ordinary call and a send in the app
  # (`ForwardCall`), which carry no token, pass untouched.
  defp live_gate(%{auth_info: %{draft_call: %{token_id: id}}} = request, tenant_id, off?, opts)
       when is_binary(id) do
    # Its reads are the decision's own process's.
    steps_possible!(opts)
    live = Pipelines.EnvironmentReleases.served(request)

    case api_access(request, tenant_id, live) do
      {:refuse, error} ->
        {:refuse, error}

      # Nothing runs (`apply_off/3`), so no block opens anything.
      _allowed when off? ->
        {request, %{}}

      allowed ->
        # The groups its clients are in are read once for both sides.
        allowed = ClientGroups.stamp(allowed)

        with {:ok, pipelines} <- served_list(tenant_id, live) do
          access =
            Pipelines.Access.live([pipelines | module_set(tenant_id, live, opts)], allowed)

          case Pipelines.Access.live_refusal(access, allowed) do
            nil ->
              {allowed |> Map.delete(:api_access) |> put_live_access(access),
               live_blocks(pipelines, allowed)}

            error ->
              {:refuse, error}
          end
        end
    end
  end

  defp live_gate(request, _tenant_id, _off?, _opts), do: {request, %{}}

  defp put_live_access(request, %{sets: []}), do: request

  defp put_live_access(request, access),
    do:
      Map.update(
        request,
        :pipeline_state,
        %{live_access: access},
        &Map.put(&1, :live_access, access)
      )

  # Its work is done with the cascade: it is not kept with the exchange.
  defp drop_live_access({:ok, %{pipeline_state: %{live_access: _}} = request, applied}),
    do: {:ok, Map.update!(request, :pipeline_state, &Map.delete(&1, :live_access)), applied}

  defp drop_live_access(result), do: result

  # The set of the module a compiled Live runs, beside the list: until a
  # compile of what was released last is done, the module holds the set before
  # it. An environment's own module holds the set its list does. One that
  # raises is left out, as Live then runs the list (`Evaluator`).
  defp module_set(tenant_id, live, opts) do
    case tenants_live?(tenant_id, live) && evaluation_mode(tenant_id, opts) do
      {:compiled, module, _version} -> [module.match_definitions()]
      _interpreted -> []
    end
  rescue
    error ->
      Logger.error(
        "Access of the compiled pipelines of tenant #{tenant_id} could not be read, " <>
          "the list decides: #{Exception.message(error)}"
      )

      []
  end

  # An environment with no release of its own yet runs the tenant's Live
  # (`apply_environment/4`).
  defp tenants_live?(_tenant_id, :default), do: true

  defp tenants_live?(tenant_id, {:releases, environment_id}),
    do: environment_set(tenant_id, environment_id) == {:ok, :default}

  defp tenants_live?(_tenant_id, {:saves, _environment_id}), do: false

  # None where an API granted the call Live: its blocks step aside there.
  defp live_blocks(_pipelines, %{api_access: {_api_id, _target}}), do: %{}

  defp live_blocks(pipelines, _request) do
    for pipeline <- pipelines,
        Pipelines.Access.restricted?(pipeline),
        into: %{},
        do: {to_string(pipeline.id), Pipelines.Access.block(pipeline)}
  end

  defp with_live_blocks(prepared, blocks) when blocks == %{}, do: prepared

  defp with_live_blocks(prepared, blocks) do
    Enum.map(prepared, fn pipeline ->
      case Map.fetch(blocks, to_string(pipeline.id)) do
        {:ok, block} -> Map.put(pipeline, :live_block, block)
        :error -> pipeline
      end
    end)
  end

  # A send from the app lays a request's drafts, or a pipeline's unsaved one,
  # over its environment's set (`auth_info.request_draft` and `open_draft`,
  # `Proxy.ForwardCall`). A call whose `Alternera-Draft` header the door
  # accepted (`auth_info.draft_call`, `Proxy.DraftCall`) lays the request's
  # drafts over what is saved, or runs what is saved, whatever its
  # environment serves: the environment gives it the variables, secrets and
  # settings alone, and the access its caller must have there too
  # (`live_gate/4`). It runs what a migration holds there as well
  # (`{:saves, :all}`), so a pipeline can be called before it answers. A copy
  # for the platform a pipeline took over from (`auth_info.without_pipeline`,
  # `Testing.OldPlatform`) runs its environment's set without that pipeline.
  defp served(request) do
    case request do
      %{auth_info: %{draft_call: %{kind: :request, request_id: request_id}}} ->
        {:request_draft, request_id, {:saves, :all}}

      %{auth_info: %{draft_call: %{kind: :saved}}} ->
        {:saved_call, "saved", {:saves, :all}}

      %{auth_info: %{request_draft: request_id}} when is_binary(request_id) ->
        {:request_draft, request_id, Pipelines.EnvironmentReleases.served(request)}

      %{auth_info: %{open_draft: %Pipelines.Pipeline{} = pipeline}} ->
        {:open_draft, pipeline, Pipelines.EnvironmentReleases.served(request)}

      %{auth_info: %{without_pipeline: %{id: _, name: _} = pipeline}} ->
        {:without_pipeline, pipeline, Pipelines.EnvironmentReleases.served(request)}

      _request ->
        Pipelines.EnvironmentReleases.served(request)
    end
  end

  @doc """
  Whether `request` runs the tenant's live pipelines: no draft, and no
  environment with a set of its own.
  """
  @spec serves_live?(map()) :: boolean()
  def serves_live?(request), do: served(request) == :default

  # Pipelines are off for the tenant: the request goes on as it came, with
  # none run. One that an access check guards is refused (503), whoever
  # sends it: the check is part of what is off, and letting the request
  # past it would open what it protects. That is a request an API that
  # checks access granted (`:api_access`), and one whose matched pipelines
  # include one with an access block.
  #
  # No step runs, so nothing here asks for the decision's own process
  # (`steps_possible!/1`) and no body is read: a body condition of a
  # guarded pipeline, assumed to hold (`Pipelines.BodyMatch`), refuses.
  #
  # A send of a draft, with a token or from the app, is refused as well: it
  # would go on with nothing of the draft run.
  defp apply_off(request, _tenant_id, {kind, _draft, _base}) when kind in @drafted do
    refuse_before_pipelines(
      request,
      Error.new(
        "pipelines_off",
        "the tenant's Pipelines feature is turned off, so the draft was not run",
        status: 503
      )
    )
  end

  defp apply_off(%{api_access: {_api_id, _target}} = request, _tenant_id, _served),
    do: refuse_before_pipelines(request, pipelines_off())

  defp apply_off(request, tenant_id, served) do
    start_time = System.monotonic_time(:microsecond)

    case served_list(tenant_id, served) do
      {:ok, pipelines} ->
        if guarded?(pipelines, request),
          do: refuse_before_pipelines(request, pipelines_off()),
          else: {:ok, untouched(request, System.monotonic_time(:microsecond) - start_time), []}

      # Whether one is guarded is not known, so none is let through.
      :unread ->
        refuse_unread(request, tenant_id, start_time)
    end
  end

  defp pipelines_off do
    Error.new(
      "pipelines_off",
      "the tenant's Pipelines feature is turned off, and an access check guards this request",
      status: 503
    )
  end

  # In the order the cascade enters them: a matched pipeline whose flow has
  # no Continue ends it, so a guarded one below it was never reached, unless
  # the body decides whether it matched. A
  # Continue's own changes to the request are not made here, so a guarded
  # pipeline that only the changed request would match is not found.
  defp guarded?(pipelines, request) do
    if Enum.any?(pipelines, &Pipelines.Access.restricted?/1) do
      request = request |> ClientGroups.stamp() |> Map.put(:body_match, :assumed)
      target = Pipelines.Matcher.request_target(request)

      pipelines
      |> Enum.sort_by(& &1.priority)
      |> Enum.reduce_while(false, fn pipeline, _guarded? ->
        cond do
          not Pipelines.Matcher.matches?(pipeline, request, target) -> {:cont, false}
          Pipelines.Access.restricted?(pipeline) -> {:halt, true}
          Pipelines.BodyMatch.body_conditions?(pipeline) -> {:cont, false}
          Pipelines.AllowedMethods.continue?(pipeline) -> {:cont, false}
          true -> {:halt, false}
        end
      end)
    else
      false
    end
  end

  # The enabled pipelines the request's environment serves.
  defp served_list(tenant_id, :default), do: read_tenant_pipelines(tenant_id)

  defp served_list(tenant_id, {:saves, environment_id}) do
    with :error <- saved_set(tenant_id, environment_id), do: :unread
  end

  defp served_list(tenant_id, {kind, _draft, _base} = served)
       when kind in @overlays,
       do: drafted_set(tenant_id, served)

  defp served_list(tenant_id, {:releases, environment_id}) do
    case environment_set(tenant_id, environment_id) do
      {:ok, :default} -> read_tenant_pipelines(tenant_id)
      {:ok, %{pipelines: prepared}} -> {:ok, prepared}
      :error -> :unread
    end
  end

  # What the engine hands back for a request no pipeline ran for.
  defp untouched(request, evaluation_time) do
    Map.merge(request, %{
      compiled_pipelines_version: nil,
      pipeline_evaluation_time_us: evaluation_time,
      pipeline_evaluation_mode: :no_host_pipelines,
      record_execution: true
    })
  end

  # The request as the APIs that check access let it through (marked with
  # the API it is to), or `{:refuse, error}`.
  defp api_access(request, tenant_id, served) do
    case ApiDefinitions.AccessTable.entries(tenant_id, access_table(served)) do
      {:ok, []} ->
        request

      {:ok, entries} ->
        decide_api(request, entries)

      # Logged by `AccessTable`: with no table this node ever served, an
      # API's request is not let through unchecked.
      :error ->
        {:refuse,
         Error.new(
           "pipelines_unavailable",
           "the API access of tenant #{tenant_id} could not be read and none was served " <>
             "on this node yet",
           status: 503
         )}
    end
  end

  defp access_table(:default), do: :live
  defp access_table({:saves, _environment_id}), do: :saved
  defp access_table({:releases, environment_id}), do: {:environment, environment_id}

  defp access_table({kind, _draft, base}) when kind in @overlays,
    do: access_table(base)

  defp decide_api(request, entries) do
    case ApiDefinitions.Access.hosted(entries, request) do
      [] ->
        request

      hosted ->
        # Its client's groups, which a scope's holders name: stamped here
        # once (`stamp/1` leaves a stamped request as it is).
        request = ClientGroups.stamp(request)

        # Only a scope it holds decides for the pipelines; an open
        # operation leaves their access blocks in force.
        case ApiDefinitions.Access.decide(hosted, request) do
          {:granted, entry} ->
            Pipelines.Access.grant(request, entry.id)

          :pass ->
            request

          {:refuse, %Error{type: "unauthenticated"} = error} ->
            {:refuse, challenge(error, request)}

          {:refuse, error} ->
            {:refuse, error}
        end
    end
  end

  # A 401 tells the client how to sign in, as its site's own 401 does
  # (`ReverseSignIn.www_authenticate/1`): the site the request's host is.
  defp challenge(error, request) do
    site =
      case SiteCache.match(ApiDefinitions.Access.request_host(request)) do
        {:ok, site} -> site
        :no_match -> nil
      end

    %{error | challenge: ReverseSignIn.www_authenticate(site)}
  end

  defp refuse_before_pipelines(request, error) do
    tracked_request =
      Map.merge(request, %{
        pipeline_result: Runner.fail_closed_stop(error, request),
        compiled_pipelines_version: nil,
        pipeline_evaluation_time_us: 0,
        pipeline_evaluation_mode: :api_access,
        record_execution: true,
        directives: %{}
      })

    {:ok, tracked_request, []}
  end

  # A request in an environment that follows saves: what is stored,
  # prepared once per clear of the tenant's lists (`saved_set/1`). A failed
  # read (logged) refuses the request: running another environment's set
  # instead would be a release nobody made here.
  defp apply_saved(request, tenant_id, environment_id, opts) do
    case saved_set(tenant_id, environment_id) do
      {:ok, prepared} -> apply_prepared(request, tenant_id, prepared, opts)
      :error -> refuse_unread(request, tenant_id, System.monotonic_time(:microsecond))
    end
  end

  # Its steps may run: asked before the drafts are read, which the decision's
  # own process then does.
  defp apply_drafts(request, tenant_id, served, live_blocks, opts) do
    steps_possible!(opts)

    case draft_run_set(tenant_id, served) do
      {:ok, prepared, off} ->
        request
        |> with_draft_store(tenant_id, served)
        |> apply_prepared(
          tenant_id,
          with_live_blocks(prepared, live_blocks),
          Keyword.put(opts, :call_targets, draft_targets(prepared, off, tenant_id))
        )
        |> drop_live_access()

      :unread ->
        refuse_unread(request, tenant_id, System.monotonic_time(:microsecond))
    end
  end

  # What the drafts' Call steps find. A pipeline whose draft is turned off is
  # in no set, and named here as such: a call to it fails as one to a pipeline
  # turned off does, instead of finding the live one.
  defp draft_targets(prepared, off, tenant_id) do
    off =
      for %{id: id, name: name} <- off, key <- [to_string(id), name], into: %{}, do: {key, :off}

    Map.merge(off, Pipelines.Releases.call_targets(prepared, tenant_id))
  end

  # A draft's run keeps caches and stores of its own, in the pipelines it
  # calls too: what a draft writes is never served to live traffic, and what
  # live traffic cached never answers for the draft.
  defp with_draft_store(request, tenant_id, {_kind, draft, _base}) do
    key = if is_binary(draft), do: draft, else: draft.id
    tenant = Scope.environment(tenant_id, Pipelines.TenantVars.environment(request))
    Map.put(request, :pipeline_store_scope, Scope.draft(tenant, to_string(key)))
  end

  # The set `base` names, with the drafts in place of their
  # pipelines. A draft has no revision, so its execution records none.
  defp drafted_set(tenant_id, served) do
    with {:ok, prepared, _off} <- draft_run_set(tenant_id, served), do: {:ok, prepared}
  end

  # `drafted_set/2`, and the drafts that are turned off.
  defp draft_run_set(tenant_id, {:without_pipeline, %{id: id} = pipeline, base}) do
    with {:ok, live} <- served_list(tenant_id, base),
         do: {:ok, Enum.reject(live, &(to_string(&1.id) == to_string(id))), [pipeline]}
  end

  defp draft_run_set(tenant_id, {_kind, _draft, base} = served) do
    with {:ok, live} <- served_list(tenant_id, base),
         {:ok, numbered} <- drafts(tenant_id, served),
         {:ok, prepared} <- prepare_drafts(tenant_id, numbered) do
      drafts = Enum.map(numbered, &elem(&1, 0))
      drafted = MapSet.new(drafts, &to_string(&1.id))
      others = Enum.reject(live, &MapSet.member?(drafted, to_string(&1.id)))
      set = Enum.sort_by(prepared ++ others, &{&1.priority, &1.name})
      {:ok, set, Enum.reject(drafts, & &1.enabled)}
    else
      # Logged where it was read.
      _error -> :unread
    end
  end

  defp drafts(_tenant_id, {:saved_call, _key, _base}), do: {:ok, []}

  defp drafts(tenant_id, {:request_draft, request_id, _base}),
    do: Pipelines.RequestDraft.numbered(request_id, tenant_id)

  defp drafts(tenant_id, {:open_draft, %{tenant_id: tenant_id} = pipeline, _base}),
    do: {:ok, [{pipeline, nil}]}

  defp drafts(tenant_id, {:open_draft, pipeline, _base}) do
    Logger.error("Unsaved draft of pipeline #{pipeline.id} refused: not tenant #{tenant_id}'s")
    {:error, :other_tenant}
  end

  defp prepare_drafts(tenant_id, drafts) do
    prepared_on_good_reads(tenant_id, fn ->
      SchemaRegistry.with_snapshot(tenant_id, :newest, fn lookup ->
        {:ok,
         for(
           {draft, save_number} <- drafts,
           draft.enabled,
           do:
             %{draft | revision: nil}
             |> compile_pipeline(:newest, lookup, nil)
             |> Map.merge(%{draft_run?: true, draft_save: save_number})
         )}
      end)
    end)
  end

  # A request in an environment that takes releases: the set of the
  # release last made live in it, prepared once per activation
  # (`environment_set/2`), or the tenant's live list until one is. A set
  # compiled for it (`Pipelines.EnvironmentCompiles`) runs its module;
  # one that is not, or whose module cannot be used, runs interpreted.
  defp apply_environment(request, tenant_id, environment_id, opts) do
    case environment_set(tenant_id, environment_id) do
      {:ok, :default} ->
        apply_live(request, tenant_id, opts)

      {:ok, %{pipelines: prepared, compiled_version: version}} when is_integer(version) ->
        case Pipelines.Evaluator.get_evaluation_mode(tenant_id, version) do
          {:compiled, _module, _version} = mode ->
            apply_compiled(request, tenant_id, prepared, mode, opts)

          :interpreted ->
            apply_prepared(request, tenant_id, prepared, opts)
        end

      {:ok, %{pipelines: prepared}} ->
        apply_prepared(request, tenant_id, prepared, opts)

      :error ->
        refuse_unread(request, tenant_id, System.monotonic_time(:microsecond))
    end
  end

  # An environment's set run by its compiled module: the module's own host
  # check, and its Call steps finding their callees in the environment's
  # set, as an interpreted request there does. The applied pipelines carry
  # those callees for the phase checks, which get no request
  # (`CallTargets.with_callees/2`).
  defp apply_compiled(request, tenant_id, prepared, {:compiled, module, _version} = mode, opts) do
    start_time = System.monotonic_time(:microsecond)
    targets = Pipelines.Releases.call_targets(prepared, tenant_id)
    request = Map.put(request, :pipeline_call_targets, targets)
    opts = Keyword.put(opts, :evaluation_mode, mode)

    if function_exported?(module, :has_pipelines_for_host?, 1) and
         not module.has_pipelines_for_host?(request[:host]) do
      evaluation_time = System.monotonic_time(:microsecond) - start_time
      emit_fast_path_telemetry(request, tenant_id, evaluation_time)

      {:ok,
       Map.merge(request, %{
         compiled_pipelines_version: nil,
         pipeline_evaluation_time_us: evaluation_time,
         pipeline_evaluation_mode: :no_host_pipelines,
         record_execution: true
       }), []}
    else
      {:ok, tracked, applied} = do_apply_pipelines_direct(request, tenant_id, start_time, opts)
      {:ok, tracked, Pipelines.CallTargets.with_callees(applied, %{targets: targets})}
    end
  end

  # A prepared list run interpreted, its Call steps finding their callees
  # in the same list.
  defp apply_prepared(request, tenant_id, prepared, opts) do
    steps_possible!(opts)
    start_time = System.monotonic_time(:microsecond)
    {targets, opts} = Keyword.pop(opts, :call_targets)
    targets = targets || Pipelines.Releases.call_targets(prepared, tenant_id)
    request = Map.put(request, :pipeline_call_targets, targets)

    # The phase checks get no request: the pipelines carry the
    # candidates their Call steps find (`CallTargets.with_callees/2`).
    opts =
      opts
      |> Keyword.put(:evaluation_mode, :interpreted)
      |> Keyword.put(
        :candidate_pipelines,
        Pipelines.CallTargets.with_callees(prepared, %{targets: targets})
      )

    do_apply_pipelines_direct(request, tenant_id, start_time, opts)
  end

  @doc """
  Reads the tenant's pipelines, and each environment's (`{id, source}`), into
  the cache unless they are there. A failed read is logged where it happens.
  Answers the compiled versions that the environments run.
  """
  @spec warm(String.t(), [{String.t(), String.t()}]) :: [integer()]
  def warm(tenant_id, environments) do
    read_tenant_pipelines(tenant_id)

    sets =
      for {id, source} <- environments,
          do:
            if(source == "saves",
              do: saved_set(tenant_id, id),
              else: environment_set(tenant_id, id)
            )

    for {:ok, %{compiled_version: version}} when is_integer(version) <- sets,
        uniq: true,
        do: version
  end

  # An environment's prepared set, with the compiled version its activation
  # records (`%{pipelines: prepared, compiled_version: version | nil}`),
  # kept in `:pipelines_cache` under
  # `{tenant_id, :environment_pipelines, environment_id}` until the tenant's
  # lists are cleared (`Pipelines.Cache.clear/2`: a save, a release made
  # live anywhere, a finished compile of an environment, on every node).
  # `:default` is kept too: the environment has no release of its own. A
  # read marks the key `{:reading, ref}` with a ref of its own and keeps
  # what it read only if the key still holds that mark, swapped in one
  # step (`:ets.select_replace/2`): a clear deletes the mark, and a read
  # begun after it puts its own, so a set read before a clear is never kept
  # after it. `{:ok, set | :default}` or
  # `:error` (logged), which is not kept.
  defp environment_set(tenant_id, environment_id) do
    kept_set({tenant_id, :environment_pipelines, environment_id}, fn ->
      read_environment_set(tenant_id, environment_id)
    end)
  end

  # What is saved, prepared, for the environments that follow saves: kept
  # under `{tenant_id, :saved_pipelines}` as an environment's set is, with
  # the Draft of every API definition (no release's versions).
  # Without what a migration holds in `environment_id`, kept apart.
  defp saved_set(tenant_id, :all), do: saved_set(tenant_id)

  defp saved_set(tenant_id, environment_id) do
    with {:ok, held} <- held_in(tenant_id, environment_id),
         {:ok, prepared} <- saved_set(tenant_id) do
      if MapSet.size(held) == 0,
        do: {:ok, prepared},
        else: {:ok, Enum.reject(prepared, &(to_string(&1.id) in held))}
    end
  end

  defp held_in(tenant_id, environment_id) do
    kept_set({tenant_id, :environment_pipelines, {:held, environment_id}}, fn ->
      with {:ok, holds} <- MigrationUnit.holds(tenant_id),
           do: {:ok, MigrationUnit.held(holds, environment_id)}
    end)
  end

  defp saved_set(tenant_id) do
    kept_set({tenant_id, :saved_pipelines}, fn ->
      with {:ok, pipelines} <- Pipelines.Releases.candidate_pipelines(tenant_id) do
        prepared_on_good_reads(tenant_id, fn ->
          SchemaRegistry.with_snapshot(tenant_id, :newest, fn lookup ->
            # In priority order, as Live's list (`read_now/1`).
            {:ok,
             pipelines
             |> Enum.map(&compile_pipeline(&1, :newest, lookup, nil))
             |> Enum.sort_by(& &1.priority)}
          end)
        end)
      end
    end)
  end

  defp kept_set(key, read) do
    case :ets.lookup(:pipelines_cache, key) do
      [{^key, {:set, set}}] ->
        {:ok, set}

      _missing_or_reading ->
        mark = {:reading, make_ref()}
        :ets.insert(:pipelines_cache, {key, mark})

        with {:ok, set} <- kept_read(key, read) do
          :ets.select_replace(:pipelines_cache, [
            {{key, mark}, [], [{:const, {key, {:set, set}}}]}
          ])

          {:ok, set}
        end
    end
  end

  defp kept_read(key, read) do
    [tenant_id, kind | rest] = Tuple.to_list(key)
    KeptReads.read({:pipelines, tenant_id, kind, rest}, read)
  end

  # The version a compile recorded on the activation, while it is compiled.
  defp compiled_version(%{compile_state: :compiled, compiled_version: version})
       when is_integer(version),
       do: version

  defp compiled_version(_activation), do: nil

  defp read_environment_set(tenant_id, environment_id) do
    case Pipelines.EnvironmentReleases.active(tenant_id, environment_id) do
      {:ok, nil} ->
        follow_live(tenant_id, environment_id)

      {:ok, active} ->
        with {:ok, pipelines} <- Pipelines.EnvironmentReleases.pipelines(tenant_id, active) do
          source = {:release, active.release}

          prepared_on_good_reads(tenant_id, fn ->
            SchemaRegistry.with_snapshot(tenant_id, source, fn lookup ->
              # In priority order, as Live's list (`read_now/1`).
              {:ok,
               %{
                 pipelines:
                   pipelines
                   |> Enum.map(&compile_pipeline(&1, source, lookup, active.release.api_versions))
                   |> Enum.sort_by(& &1.priority),
                 compiled_version: compiled_version(active.activation)
               }}
            end)
          end)
        end

      :error ->
        :error
    end
  end

  # No release of its own: Live's list, unless a migration has another answer
  # here than in Live.
  defp follow_live(tenant_id, environment_id) do
    with {:ok, holds} <- MigrationUnit.holds(tenant_id) do
      if MigrationUnit.held(holds, environment_id, true) == MigrationUnit.held(holds, nil) do
        {:ok, :default}
      else
        with {:ok, prepared} <- read_now(tenant_id, environment_id),
             do: {:ok, %{pipelines: prepared, compiled_version: nil}}
      end
    end
  end

  defp apply_live(request, tenant_id, opts) do
    host = request[:host]
    start_time = System.monotonic_time(:microsecond)

    # The mode is resolved once, here: a compiled tenant's host check is the
    # module's own function (no per-host ETS verdict), and the evaluation
    # below is handed the same mode, so both agree on it.
    mode = evaluation_mode(tenant_id, opts)
    opts = Keyword.put(opts, :evaluation_mode, mode)

    # Fast path: check if ANY pipeline has a host_pattern that matches this host
    case Pipelines.Evaluator.has_pipelines_for_host?(tenant_id, host, mode) do
      :no_pipelines ->
        # Fast path: no pipeline's host_pattern matches - skip evaluation entirely
        evaluation_time = System.monotonic_time(:microsecond) - start_time
        emit_fast_path_telemetry(request, tenant_id, evaluation_time)

        tracked_request =
          Map.merge(request, %{
            compiled_pipelines_version: nil,
            pipeline_evaluation_time_us: evaluation_time,
            pipeline_evaluation_mode: :no_host_pipelines,
            record_execution: true
          })

        {:ok, tracked_request, []}

      _has_pipelines_or_not_cached ->
        # There are pipelines for this host - evaluate directly
        # HTTP/2 pools have their own backpressure (queue wait, retry logic)
        # so we don't need admission control here
        steps_possible!(opts)
        do_apply_pipelines_direct(request, tenant_id, start_time, opts)
    end
  end

  @doc """
  Applies pipelines and returns an explicit `ForwardingDecision` per
  contract `specs/021-implement-a-byte/contracts/internal-modules.md` §
  RuleEngine. Used by the forwarding path that keeps the request bytes as received (FR-013) to detect
  whether pipelines left the request untouched.

  Returns one of:
    - `{:unchanged, tracked_request, applied_pipelines}` — no pipelines matched or
      pipelines were read-only. `tracked_request` carries the engine's
      bookkeeping (`:pipeline_evaluation_mode`, `:pipeline_evaluation_time_us`,
      `:compiled_pipelines_version`, `:record_execution`) even when no pipeline
      mutation happened, so the recorder can still surface "engine ran in
      mode X". `applied_pipelines` is `[]` in this case.
    - `{:transformed, transformed_request, applied_pipelines}` — pipelines
      mutated the request. `applied_pipelines` is the list of pipelines that
      fired (used by the recorder to populate `applied_pipeline_ids`).

  A pipeline that answered the request itself (a Respond step, or On error
  answering a failure) or failed it leaves that in the tracked request's
  `:pipeline_result` (`Pipelines.Runner.finish_cascade/2`); the codec acts
  on it.
  """
  @spec apply_with_decision(map, term, keyword()) ::
          {:unchanged, map, [map]} | {:transformed, map, [map]}
  def apply_with_decision(request, tenant_id, opts \\ []) do
    case apply_pipelines(request, tenant_id, opts) do
      {:ok, transformed, applied_pipelines}
      when applied_pipelines == [] ->
        {:unchanged, transformed, []}

      {:ok, transformed, applied_pipelines} ->
        if transformed_equivalent?(transformed, request) do
          {:unchanged, transformed, applied_pipelines}
        else
          {:transformed, transformed, applied_pipelines}
        end
    end
  end

  # The engine annotates `transformed` with bookkeeping fields
  # (`:pipeline_evaluation_mode`, `:pipeline_evaluation_time_us`, etc.) that the
  # original `request` doesn't have, so `transformed == request` is
  # almost never true even when no semantically-meaningful change
  # happened. Compare only the fields the wire form is derived from.
  @pipeline_meta_fields [
    # The process that owns the exchange when the decision runs elsewhere
    # (`Pipelines.Runner.flight_owner/1`).
    :pipeline_owner,
    :compiled_pipelines_version,
    :pipeline_evaluation_time_us,
    :pipeline_evaluation_mode,
    :record_execution,
    :pipelines_applied,
    :matching_pipelines,
    :directives,
    # The variables request steps set (`Pipelines.Runner`): exchange state,
    # not part of the wire form. So are the runner's decisions and budgets
    # and the cascade's answer or failure.
    :pipeline_vars,
    :pipeline_state,
    # The values the pipeline's path template matched (`Pipelines.PathParams`).
    :path_params,
    :pipeline_result,
    # Which pipeline set evaluated the request (`Pipelines.AllowedMethods`).
    :pipeline_set,
    # The callees of a set run interpreted (`apply_prepared/4`).
    :pipeline_call_targets
  ]

  defp transformed_equivalent?(transformed, request) do
    Map.drop(transformed, @pipeline_meta_fields) == Map.drop(request, @pipeline_meta_fields)
  end

  # The `:apply` pair is what the stage-overhead series (`overhead_routing`,
  # PerformanceMetrics) and `Telemetry.PipelinesHandler` read. Emitting it only
  # past the host check left every request to a host with no pipelines out
  # of the series, so its average described only the requests that had
  # candidates. Same keys as `do_apply_pipelines_direct/4`, plus the mode.
  defp emit_fast_path_telemetry(request, tenant_id, duration_us) do
    metadata = %{
      tenant_id: tenant_id,
      request_method: request[:method],
      request_host: request[:host],
      evaluation_mode: :no_host_pipelines
    }

    :telemetry.execute(
      [:alternera, :pipelines, :apply, :start],
      %{system_time: System.system_time()},
      metadata
    )

    :telemetry.execute(
      [:alternera, :pipelines, :apply, :stop],
      %{duration: duration_us, pipelines_matched: 0, transformed: false},
      Map.put(metadata, :pipeline_ids, [])
    )
  end

  # Direct pipeline evaluation without GenServer serialization
  # This is the hot path - must be fast and concurrent
  defp do_apply_pipelines_direct(request, tenant_id, start_time, opts) do
    # The client's groups, for `client_group` conditions (`Proxy.ClientGroups`):
    # read here, past the host fast path, so a request no pipeline can match
    # never looks them up.
    request = ClientGroups.stamp(request)

    metadata = %{
      tenant_id: tenant_id,
      request_method: request[:method],
      request_host: request[:host]
    }

    # Emit telemetry start event
    :telemetry.execute(
      [:alternera, :pipelines, :apply, :start],
      %{system_time: System.system_time()},
      metadata
    )

    # Only the interpreted path consumes this pipeline list — compiled evaluation
    # matches against pipelines baked into the module. The mode `apply_pipelines/3`
    # resolved lets compiled requests skip the fetch entirely, including
    # the DB read + compile_pipeline/1 pass on a cache miss. The mode is
    # handed on to `Pipelines.Evaluator.evaluate/4`, so the request resolves it
    # once and the host check, the list and the evaluation agree on it.
    mode = Keyword.fetch!(opts, :evaluation_mode)

    pipelines =
      cond do
        candidates = Keyword.get(opts, :candidate_pipelines) ->
          candidates

        mode == :interpreted ->
          cache_start = System.monotonic_time(:microsecond)
          {pipelines, cache_hit?} = get_tenant_pipelines_direct(tenant_id)
          cache_duration = System.monotonic_time(:microsecond) - cache_start

          # Emit cache telemetry
          :telemetry.execute(
            [:alternera, :pipelines, :cache, if(cache_hit?, do: :hit, else: :miss)],
            %{duration: cache_duration, pipelines_count: list_length(pipelines)},
            metadata
          )

          bump_stat(if(cache_hit?, do: :cache_hits, else: :cache_misses))

          pipelines

        true ->
          nil
      end

    # Find matching pipelines and apply transformations
    case process_request_direct(request, pipelines, tenant_id, start_time, opts) do
      {:ok, transformed_request, applied_pipelines} ->
        # Calculate total duration
        total_duration = System.monotonic_time(:microsecond) - start_time

        # Emit telemetry stop event
        :telemetry.execute(
          [:alternera, :pipelines, :apply, :stop],
          %{
            duration: total_duration,
            pipelines_matched: length(applied_pipelines),
            transformed: request != transformed_request
          },
          Map.put(metadata, :pipeline_ids, Enum.map(applied_pipelines, & &1.id))
        )

        bump_stat(:requests_processed)
        if applied_pipelines != [], do: bump_stat(:pipelines_applied)

        {:ok, transformed_request, applied_pipelines}
    end
  end

  # ── statistics ──────────────────────────────────────────────────────────

  @doc false
  # Creates the statistics counters when they do not exist yet. Called at
  # boot by `Pipelines.Cache.start/0`, so the request path finds them;
  # idempotent, so an `init/1` after a restart keeps the counts.
  def ensure_stats do
    case :persistent_term.get(@stats_key, nil) do
      nil ->
        :persistent_term.put(
          @stats_key,
          :counters.new(map_size(@stat_index), [:write_concurrency])
        )

        :ok

      _ref ->
        :ok
    end
  end

  defp bump_stat(name) do
    case :persistent_term.get(@stats_key, nil) do
      nil -> :ok
      ref -> :counters.add(ref, Map.fetch!(@stat_index, name), 1)
    end
  end

  defp read_stats do
    case :persistent_term.get(@stats_key, nil) do
      nil -> Map.new(@stat_index, fn {name, _index} -> {name, 0} end)
      ref -> Map.new(@stat_index, fn {name, index} -> {name, :counters.get(ref, index)} end)
    end
  end

  # How this request is evaluated: `:interpreted` or `{:compiled, module,
  # version}`. A cached ETS read (`Pipelines.Evaluator.get_evaluation_mode/2`).
  defp evaluation_mode(tenant_id, opts) do
    Pipelines.Evaluator.get_evaluation_mode(
      tenant_id,
      Keyword.get(opts, :compiled_version_override)
    )
  end

  @doc """
  The tenant's enabled pipelines, prepared, from the interpreted cache
  (`{tenant_id, :pipelines}` in `:pipelines_cache`), filling it on a miss.
  Pipeline calls read their callees from it
  (`Pipelines.CallTargets`), in compiled mode too.
  """
  @spec tenant_pipelines(String.t()) :: [map()]
  def tenant_pipelines(tenant_id) do
    case read_tenant_pipelines(tenant_id) do
      {:ok, pipelines} -> pipelines
      :unread -> []
    end
  end

  @doc """
  `tenant_pipelines/1` that says when the list could not be read and this
  node has served none (`:unread`): the request is then refused
  (`refuse_unread/3`), and the host index that decides the fast path is
  not built (`Pipelines.Evaluator.has_pipelines_for_host?/3`), since an
  index of no pipelines would send every request past the refusal.
  """
  @spec read_tenant_pipelines(String.t()) :: {:ok, [map()]} | :unread
  def read_tenant_pipelines(tenant_id) do
    case get_tenant_pipelines_direct(tenant_id) do
      {:unread, _cache_hit?} -> :unread
      {pipelines, _cache_hit?} -> {:ok, pipelines}
    end
  end

  # How long a builder's lock on a tenant's list holds before another may
  # take it over (`fill_pipelines/2`).
  @store_lock_ms 5_000
  # How long a request that missed waits for another's build before it
  # builds a list of its own, and how often it looks. The wait is also how
  # long a read may take while there is something to answer with
  # (`read_pipelines/1`): `fill_wait_ms/0`, read through `ScopedEnv`
  # (`:pipelines_fill_wait_ms`, unset in every config), so a test can
  # shorten it for its own calls rather than wait out the two seconds.
  @fill_wait_ms 2_000
  @fill_poll_ms 2
  # After a read of the tenant's pipelines failed, how long a request that
  # misses takes the list last served without reading again (`{tenant_id,
  # :pipelines_unread}`).
  @unread_retry_ms 5_000

  defp fill_wait_ms, do: Alternera.ScopedEnv.get(:pipelines_fill_wait_ms, @fill_wait_ms)

  # Get pipelines directly from ETS cache without GenServer
  # Returns {pipelines, cache_hit?}
  defp get_tenant_pipelines_direct(tenant_id) do
    case cached_pipelines(tenant_id) do
      pipelines when is_list(pipelines) ->
        # Cache hit
        {pipelines, true}

      :miss ->
        case recently_unread(tenant_id) do
          {:served, pipelines} ->
            {pipelines, false}

          :read ->
            {fill_pipelines(tenant_id, System.monotonic_time(:millisecond) + fill_wait_ms()),
             false}
        end
    end
  end

  # A read that failed a moment ago is not tried again by every request
  # that misses: with the database away, each read waits out the pool's
  # queue (seconds), and a request looks its tenant's list up more than
  # once, so a request on a cold cache took 24-30 s before it ran on the
  # list last served. Until the retry, the list last served answers at
  # once; `Cache.clear/2` drops the mark (a save reached the database).
  defp recently_unread(tenant_id) do
    with [{_key, retry_at}] <- :ets.lookup(:pipelines_cache, {tenant_id, :pipelines_unread}),
         true <- System.monotonic_time(:millisecond) < retry_at,
         pipelines when is_list(pipelines) <- served_list(tenant_id) do
      {:served, pipelines}
    else
      _read -> :read
    end
  rescue
    ArgumentError -> :read
  end

  @doc """
  The tenant's cached list of prepared pipelines (`{tenant_id, :pipelines}`
  in `:pipelines_cache`), or `:miss`.

  The row names where `:persistent_term` keeps the list rather than holding
  it: a lookup copies an ETS value into the process that reads it, and the
  interpreted cascade read the list on every request, a copy of the
  tenant's every pipeline (182 KB for 31 of them) per request. A
  persistent term is read in place. The row stays the authority: deleting
  it, as every invalidation does, is a miss, and the next request stores a
  new list under a new key. A row holding the list itself (a test that
  puts one) is read as before.
  """
  @spec cached_pipelines(String.t()) :: [map()] | :miss
  def cached_pipelines(tenant_id) do
    case :ets.lookup(:pipelines_cache, {tenant_id, :pipelines}) do
      [{_key, {:persistent_term, key}}] ->
        # Erased by a clear that came after the row was read: a miss.
        case :persistent_term.get(key, :gone) do
          :gone -> :miss
          pipelines -> pipelines
        end

      [{_key, pipelines}] when is_list(pipelines) ->
        pipelines

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  # After an invalidation every request in flight misses at once. One of
  # them, the builder, reads the tenant's pipelines and stores the list; the
  # others wait for it and read the list it stored. Each reading the
  # database for itself made a save under load cost hundreds of
  # milliseconds per request (match p50 219 ms in the 300 ms after a
  # clear), and each storing its own list replaced the one before: an
  # erase makes the VM scan every process, and a request that had just read
  # the row found its list gone and missed again, so the burst fed itself.
  #
  # The lock is a row of its own, `{tenant_id, :pipelines_storing}`, a
  # `SingleFlight` claim owned by the builder; one a builder left behind (it
  # was killed between taking and freeing it) is taken over as soon as a
  # waiter finds the builder dead, and after 5,000 ms whatever its builder.
  # `Pipelines.Cache.clear/2` deletes the lock before
  # the list's row, so a builder that read the database before a save
  # finds its claim gone once it has stored, and takes its list back out:
  # it never stands for pipelines a save has changed. A waiter that sees
  # neither a list nor a lock (the build failed, or was cleared) tries to
  # build itself; one that waited 2,000 ms takes the list last stored, and
  # only with none builds a list of its own, storing nothing (every waiter
  # reading the database at once was the herd a slow build made). A read
  # that failed is not cached: "could not read" is not "no pipelines", and
  # an empty entry would stand until the tenant's next pipeline write. That
  # request gets the list last stored (`last_served/1`), and with none the
  # request is refused (`:unread`): a tenant's auth and routing pipelines
  # are never all skipped at once.
  defp fill_pipelines(tenant_id, deadline) do
    # The wait loops through `await_pipelines/2` and back here, so neither
    # function rescues around the call that continues it.
    case take_store_lock(tenant_id) do
      {:ok, claim} -> build_and_store(tenant_id, claim)
      :held -> await_pipelines(tenant_id, deadline)
      :no_table -> build_pipelines(tenant_id)
    end
  end

  # The builder before may have stored its list and let go between this
  # request's miss and its claim: that list is current, so it is taken rather
  # than built again.
  defp build_and_store(tenant_id, claim) do
    with :miss <- cached_pipelines(tenant_id),
         {:ok, prepared} <- read_pipelines(tenant_id) do
      store_pipelines(tenant_id, prepared, claim)
      prepared
    else
      :error -> last_served(tenant_id)
      stored when is_list(stored) -> stored
    end
  after
    SingleFlight.release(:pipelines_cache, claim)
  end

  defp await_pipelines(tenant_id, deadline) do
    Process.sleep(@fill_poll_ms)

    case cached_pipelines(tenant_id) do
      pipelines when is_list(pipelines) ->
        pipelines

      :miss ->
        cond do
          System.monotonic_time(:millisecond) < deadline ->
            fill_pipelines(tenant_id, deadline)

          (served = served_list(tenant_id)) != :none ->
            Logger.warning(
              "Pipelines of tenant #{tenant_id} still building after #{fill_wait_ms()}ms: " <>
                "serving the list last served"
            )

            served

          true ->
            build_pipelines(tenant_id)
        end
    end
  end

  # A list for this request alone.
  defp build_pipelines(tenant_id) do
    case read_pipelines(tenant_id) do
      {:ok, prepared} -> prepared
      :error -> last_served(tenant_id)
    end
  end

  # The row `{tenant_id, :pipelines_served}` names the newest list stored and
  # outlives a clear, which is why `erase_pipelines/1` spares that list; the
  # next list stored replaces it, and deleting the tenant drops it
  # (`Cache.forget_tenant/1`). A node that has stored none has nothing to
  # keep to: `:unread`, and the request is refused rather than run with no
  # pipeline (`refuse_unread/3`; until 2026-11-02 it ran none, which let
  # every request past the tenant's auth and routing pipelines).
  defp last_served(tenant_id) do
    case served_list(tenant_id) do
      :none ->
        Logger.error("Pipelines of tenant #{tenant_id} unread and none served yet: refusing")
        :unread

      pipelines ->
        Logger.error("Pipelines of tenant #{tenant_id} unread: keeping the list last served")
        pipelines
    end
  end

  # The list last served to the tenant on this node, or `:none`.
  defp served_list(tenant_id) do
    with [{_key, list_key}] <- :ets.lookup(:pipelines_cache, {tenant_id, :pipelines_served}),
         pipelines when is_list(pipelines) <- :persistent_term.get(list_key, :gone) do
      pipelines
    else
      _none -> :none
    end
  rescue
    ArgumentError -> :none
  end

  # A read with something to answer with besides (a list served before, or
  # a read that just failed and will refuse) gets `fill_wait_ms/0`, the
  # time a request waits for another's build: past it the database is
  # taken for away, the read is given up and the list last served answers.
  # With neither, the request has nothing else to run on and waits for the
  # read. The outcome marks the tenant read or unread.
  defp read_pipelines(tenant_id) do
    result =
      if served_list(tenant_id) == :none and not unread_marked?(tenant_id),
        do: read_now(tenant_id),
        else: read_within(tenant_id, fill_wait_ms())

    mark_read(tenant_id, result)
    result
  end

  defp read_now(tenant_id, environment_id \\ nil) do
    KeptReads.read({:pipelines, tenant_id, :live, environment_id}, fn ->
      prepare_now(tenant_id, environment_id)
    end)
  end

  defp prepare_now(tenant_id, environment_id) do
    with {:ok, pipelines} <- fetch_pipelines_inline(tenant_id, environment_id) do
      # The registry's bodies read once for the whole list, and only when a
      # step names one (`SchemaRegistry.with_snapshot/3`).
      # The API versions live traffic reads, read once for the whole list
      # (`ApiDefinitions.ApiVersions.live/1`); a failed read (logged) leaves
      # each step to read them itself.
      prepared_on_good_reads(tenant_id, fn ->
        api_versions =
          case ApiVersions.live(tenant_id) do
            {:ok, versions} -> versions
            :error -> :unset
          end

        SchemaRegistry.with_snapshot(tenant_id, :live, fn lookup ->
          # In priority order, as the cascade tries them, so it need not sort
          # the list again for every request (`Evaluator`'s check).
          {:ok,
           pipelines
           |> Enum.map(&compile_pipeline(&1, :live, lookup, api_versions))
           |> Enum.sort_by(& &1.priority)}
        end)
      end)
    end
  end

  # A list prepared while a read of what its steps name failed (an API
  # definition, a release, a registry schema: `Pipelines.ReadFailures`) is
  # not a list to keep: the step was prepared as unavailable, as one that
  # names a definition that does not exist, and kept that way it failed
  # every request through it until the next save. `:error` instead, as when
  # the list itself cannot be read: the callers keep nothing and read again.
  #
  # Only `@poor_read_tries` times in a row, counted per tenant
  # (`{tenant_id, :pipelines_poor_reads}`). A read that fails every time is
  # not a database that is away: not kept for ever, the tenant's saves would
  # never be served, and a node with no list from before would refuse all
  # of its traffic. Past the count the list is kept as it is, the step
  # unavailable, as before there was this check.
  @poor_read_tries 3

  defp prepared_on_good_reads(tenant_id, prepare) do
    case ReadFailures.watch(prepare) do
      {{:ok, _prepared} = result, [_ | _] = failures} ->
        names = failures |> Enum.uniq() |> Enum.join(", ")

        if poor_reads(tenant_id) > @poor_read_tries do
          Logger.error(
            "The pipelines of tenant #{tenant_id} were prepared on reads that failed " <>
              "(#{names}) more than #{@poor_read_tries} times in a row: kept, " <>
              "with the steps that needed them unavailable"
          )

          result
        else
          Logger.error(
            "The pipelines of tenant #{tenant_id} were prepared on reads that failed " <>
              "(#{names}): not kept"
          )

          :error
        end

      {{:ok, _prepared} = result, []} ->
        forget_poor_reads(tenant_id)
        result

      {result, _failures} ->
        result
    end
  end

  # How many lists in a row, this one included, were prepared on a failed
  # read. Without the table there is nothing to count in: never past the
  # limit.
  defp poor_reads(tenant_id) do
    :ets.update_counter(:pipelines_cache, {tenant_id, :pipelines_poor_reads}, 1, {nil, 0})
  rescue
    ArgumentError -> 0
  end

  defp forget_poor_reads(tenant_id) do
    :ets.delete(:pipelines_cache, {tenant_id, :pipelines_poor_reads})
  rescue
    ArgumentError -> true
  end

  defp read_within(tenant_id, ms) do
    # The task catches what the read raises, so that a raising read falls
    # back like a slow one instead of taking the linked request down with it
    # (no task supervisor: the engine also runs on nodes without the app's).
    task = Task.async(fn -> caught(fn -> read_now(tenant_id) end) end)

    case Task.yield(task, ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:caught, reason}} ->
        Logger.error("Reading the pipelines of tenant #{tenant_id} failed: #{inspect(reason)}")
        :error

      {:ok, result} ->
        result

      {:exit, reason} ->
        Logger.error("Reading the pipelines of tenant #{tenant_id} failed: #{inspect(reason)}")
        :error

      nil ->
        Logger.error(
          "Pipelines of tenant #{tenant_id} not read within #{ms}ms: given up, " <>
            "taking the database for unavailable"
        )

        :error
    end
  end

  defp caught(fun) do
    fun.()
  catch
    kind, reason -> {:caught, {kind, reason}}
  end

  defp unread_marked?(tenant_id) do
    :ets.member(:pipelines_cache, {tenant_id, :pipelines_unread})
  rescue
    ArgumentError -> false
  end

  # Without the table (`fill_pipelines/2`'s `:no_table`) there is nothing to mark.
  defp mark_read(tenant_id, result) do
    case result do
      {:ok, _pipelines} ->
        :ets.delete(:pipelines_cache, {tenant_id, :pipelines_unread})

      :error ->
        retry_at = System.monotonic_time(:millisecond) + @unread_retry_ms
        :ets.insert(:pipelines_cache, {{tenant_id, :pipelines_unread}, retry_at})
    end
  rescue
    ArgumentError -> true
  end

  defp take_store_lock(tenant_id) do
    SingleFlight.claim(:pipelines_cache, {tenant_id, :pipelines_storing},
      max_age_ms: @store_lock_ms,
      label: "tenant #{tenant_id}'s pipelines"
    )
  rescue
    ArgumentError ->
      Logger.error("Pipelines cache table is missing; tenant #{tenant_id}'s list is not cached")

      :no_table
  end

  # A new key each time: putting a new persistent term costs nothing more,
  # replacing one makes the VM scan every process. The lists it replaces are
  # erased by this process (`{:sweep_pipelines, key}`), once, and not by
  # the requests that missed together after an invalidation.
  #
  # Stored first, then checked: a clear deletes the lock before the row, so
  # a lock still holding `claim` after the row is in means no clear came in
  # between, and a lock gone (or taken over) means one did and the row goes
  # again.
  defp store_pipelines(tenant_id, prepared, claim) do
    key = {__MODULE__, :pipelines, tenant_id, System.unique_integer([:positive, :monotonic])}
    row = {{tenant_id, :pipelines}, {:persistent_term, key}}
    :persistent_term.put(key, prepared)
    :ets.insert(:pipelines_cache, row)

    if SingleFlight.held?(:pipelines_cache, claim) do
      :ets.insert(:pipelines_cache, {{tenant_id, :pipelines_served}, key})
      GenServer.cast(server_name(), {:sweep_pipelines, key})
    else
      :ets.delete_object(:pipelines_cache, row)
      :persistent_term.erase(key)
    end
  end

  @doc """
  Tells the other nodes a tenant is gone, so that each drops what its engine
  keeps for it (`Cache.forget_tenant/1`). The rest of a deleted tenant's
  per-node state converges through TTLs and reloads; the list a node last
  served is only ever replaced by a newer one, which never comes.
  """
  @spec announce_tenant_deleted(String.t()) :: :ok
  def announce_tenant_deleted(tenant_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      "pipelines:releases",
      {:tenant_deleted, tenant_id, node()}
    )
  end

  @doc """
  Erases the lists `:persistent_term` keeps for `tenant_id` (`:all` for
  every tenant), except the one `{tenant_id, :pipelines_served}` names.
  `Pipelines.Cache.clear/2` calls it with the row already gone. Each erase
  makes the VM scan every process, so it is done when a list is replaced or
  the cache cleared, never per request.
  """
  @spec erase_pipelines(String.t() | :all) :: :ok
  def erase_pipelines(tenant_id) do
    for {{__MODULE__, :pipelines, owner, _n} = key, _list} <- :persistent_term.get(),
        tenant_id == :all or owner == tenant_id,
        not served?(owner, key),
        do: :persistent_term.erase(key)

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp served?(tenant_id, key),
    do:
      :ets.lookup(:pipelines_cache, {tenant_id, :pipelines_served}) == [
        {{tenant_id, :pipelines_served}, key}
      ]

  # The lists of `stored`'s tenant stored before it. Keys are numbered in
  # the order they are stored and the row only ever names a newer one, so
  # an older key is one the row no longer names. Reading the row instead
  # raced a build: a sweep that read the row while an invalidation had it
  # deleted, then listed the terms after the next build had stored, erased
  # the list the row had just come to name.
  defp sweep_pipelines({__MODULE__, :pipelines, tenant_id, stored_n}) do
    for {{__MODULE__, :pipelines, ^tenant_id, n} = key, _list} <- :persistent_term.get(),
        n < stored_n,
        do: :persistent_term.erase(key)

    :ok
  rescue
    ArgumentError -> :ok
  end

  # `{:ok, pipelines}` or `:error` (logged).
  defp fetch_pipelines_inline(tenant_id, environment_id),
    do: Pipelines.Releases.live_pipelines(tenant_id, environment_id)

  defp list_length(:unread), do: 0
  defp list_length(pipelines), do: length(pipelines)

  # The tenant's list could not be read and this node has served none: the
  # request fails closed with a 503 (`Runner.fail_closed_stop/2`), as a
  # cascade's failure would, so the tenant's auth and routing pipelines
  # are never skipped for want of a database. Nothing ran, so no execution
  # is recorded; the stop goes on the exchange's metadata as any other.
  defp refuse_unread(request, tenant_id, start_time) do
    error =
      Error.new(
        "pipelines_unavailable",
        "the pipelines of tenant #{tenant_id} could not be read and none were served on " <>
          "this node yet",
        status: 503
      )

    tracked_request =
      Map.merge(request, %{
        pipeline_result: Runner.fail_closed_stop(error, request),
        compiled_pipelines_version: nil,
        pipeline_evaluation_time_us: System.monotonic_time(:microsecond) - start_time,
        pipeline_evaluation_mode: :interpreted,
        record_execution: true,
        directives: %{}
      })

    {:ok, tracked_request, []}
  end

  # Evaluate and attach the execution data the recorder writes.
  defp process_request_direct(request, :unread, tenant_id, start_time, _opts),
    do: refuse_unread(request, tenant_id, start_time)

  defp process_request_direct(request, pipelines, tenant_id, start_time, opts) do
    case Pipelines.Evaluator.evaluate(request, tenant_id, pipelines, opts) do
      {:ok, evaluated_request, applied_pipelines} ->
        execution_time_us = System.monotonic_time(:microsecond) - start_time

        {transformed_request, applied_with_execution} =
          with_execution_data(
            evaluated_request,
            applied_pipelines,
            request,
            tenant_id,
            execution_time_us
          )

        {:ok, transformed_request, applied_with_execution}
    end
  end

  @doc """
  Clears the cache for a specific tenant or all tenants.
  """
  def clear_cache(tenant_id \\ :all) do
    GenServer.cast(server_name(), {:clear_cache, tenant_id})
  end

  @doc """
  Gets statistics about pipeline processing: `requests_processed`,
  `pipelines_applied`, `cache_hits`, `cache_misses` and `errors`, counted
  since the node started. The counters are read by the engine process, so
  the call also waits for every message the engine had queued before it.
  """
  def get_stats do
    GenServer.call(server_name(), :get_stats)
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    test_mode = Keyword.get(opts, :test_mode, false)
    ensure_stats()

    state = %{
      # Track test mode for conditional behavior
      test_mode: test_mode
    }

    # In test mode, skip the PubSub subscription
    unless test_mode do
      # Subscribe to pipeline changes for cache invalidation
      Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:changes")

      # Release control's messages have a topic of their own: during a rolling
      # deploy a node on older code is not subscribed to it, so it never gets a
      # message it has no clause for, and it picks the change up as it did
      # before them (`SettingsCache`'s reload, the cache's TTL).
      Phoenix.PubSub.subscribe(Alternera.PubSub, "pipelines:releases")

      Logger.info("Pipelines.Engine started")
    end

    {:ok, state}
  end

  @impl true
  def handle_call(:get_stats, _from, state) do
    {:reply, read_stats(), state}
  end

  @impl true
  def handle_cast({:clear_cache, tenant_id}, state) do
    Cache.clear(tenant_id)
    {:noreply, state}
  end

  def handle_cast({:sweep_pipelines, stored}, state) do
    sweep_pipelines(stored)
    {:noreply, state}
  end

  # A pipeline write on another node (`Pipelines.Changes.ClearCacheAfterChange`
  # broadcasts on `pipelines:changes` with the node it ran on). The hook
  # already cleared this node's cache synchronously when the write was
  # local, so the message from this node is only acknowledged: clearing it
  # again would be a second scan of `:pipelines_cache` under its write lock
  # for nothing. A two-element message is one from a node running older code
  # and is cleared as before.
  # A release took a compiled tenant to interpreted
  # (`Pipelines.Releases`). Each node caches the mode for minutes, and
  # another node would go on serving the old version.
  @impl true
  def handle_info({:pipelines_released, tenant_id, origin}, state) do
    if origin != node() do
      Pipelines.Evaluator.refresh_eval_mode_cache(tenant_id)
      Pipelines.Cache.clear(tenant_id, :pipeline_released)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({event, tenant_id, origin}, state)
      when event in [:pipeline_changed, :pipelines_deleted] do
    if origin == node() do
      {:noreply, state}
    else
      handle_info({event, tenant_id}, state)
    end
  end

  @impl true
  def handle_info({event, tenant_id}, state)
      when event in [:pipeline_changed, :pipelines_deleted] do
    Logger.debug("Pipelines changed for tenant #{tenant_id} (#{event}), invalidating cache")

    # The tenant's prepared pipelines, the bare legacy key, its host index
    # and its per-host verdicts. The compiled host-pattern regexes
    # (`Matcher.compile_pattern/1`) are keyed `{:pattern, pattern}` by the
    # pattern text alone: the same text always compiles to the same regex,
    # so they never go stale and are not cleared here.
    Pipelines.Cache.clear(tenant_id, event)

    {:noreply, state}
  end

  # A release moved what a request of the tenant reads from `SettingsCache`,
  # which is per node (`Pipelines.Releases`): without this a token revoked on
  # one node would open previews on the others until their periodic reload.
  @impl true
  def handle_info({:release_settings_changed, tenant_id, origin}, state) do
    if origin != node(), do: Pipelines.Releases.reload_settings(tenant_id)
    {:noreply, state}
  end

  # A tenant deleted on another node (`announce_tenant_deleted/1`).
  @impl true
  def handle_info({:tenant_deleted, tenant_id, origin}, state) do
    if origin != node(), do: Cache.forget_tenant(tenant_id)
    {:noreply, state}
  end

  # A tenant variable changed on some node (`Testing.Changes.
  # InvalidateVariableCache`): the variables pipeline steps resolve are read
  # from `Testing.VariableSubstitutor`'s cache, which is per node, so every
  # node drops the tenant's entries. The writing node did already; doing
  # it twice is harmless. Then the plugins that hold values outside a run
  # (a plugin host's members) take the new ones (`VariableReaders`).
  @impl true
  def handle_info({:variables_changed, tenant_id}, state) do
    Hooks.invalidate_variable_cache(tenant_id)
    VariableReaders.changed(tenant_id)
    {:noreply, state}
  end

  # A message this code does not know, from a node running newer code during a
  # rolling deploy. A crash here would lose whatever the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "Pipelines.Engine ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # Private Functions

  # One cache entry: the pipeline as a map, its host pattern compiled, and its
  # flow and On error prepared once (`Runner.prepare/2`, which logs any step that
  # cannot run) so the interpreted request path never re-reads stored
  # settings.
  # What a cached pipeline carries: the record's fields the runtime reads,
  # its compiled host pattern and its prepared steps. Ash's metadata, the
  # timestamps, the editor's saved step outputs and linked exchange, and the
  # relationships and calculations that were not loaded are left out: they
  # were half of the list's size, and nothing on a request reads them.
  @uncached_fields [
    :__meta__,
    :__metadata__,
    :inserted_at,
    :updated_at,
    :step_outputs,
    :linked_exchange_snapshot,
    :linked_exchange_snapshot_at,
    :source_exchange_id
  ]

  # `schemas`: the registry bodies the steps read (`SchemaRegistry`):
  # `:live` for live traffic, `:newest` for an environment that follows
  # saves.
  # `lookup`, when given, is those bodies read ahead for a whole list
  # (`SchemaRegistry.with_snapshot/3`).
  # `api_versions`: the API versions a step with no version of its own
  # reads (`ApiDefinitions.ApiVersions`), read once for the list: for
  # `:live` what live traffic reads, for `:newest` those a ready release
  # aimed at by the preview recorded; nil for none. `:unset` leaves each
  # step to read them.
  defp compile_pipeline(pipeline, schemas, lookup, api_versions) do
    identity =
      %{
        tenant_id: pipeline.tenant_id,
        pipeline_id: pipeline.id,
        pipeline_name: pipeline.name,
        schemas: schemas
      }
      |> then(&if(lookup, do: Map.put(&1, :schema_lookup, lookup), else: &1))
      |> then(&if(api_versions == :unset, do: &1, else: Map.put(&1, :api_versions, api_versions)))

    pipeline
    |> Map.from_struct()
    # The inner parameters it fills for the wrappers around it
    # (`Runner`'s check, spec 059 FR-025, Q10), from the stored sections.
    |> Map.put(:outer_fills, Pipelines.Nesting.outer_fills(pipeline))
    |> Map.drop(@uncached_fields)
    |> Map.reject(fn {_field, value} -> match?(%Ash.NotLoaded{}, value) end)
    |> Map.put(:compiled_pattern, Pipelines.Matcher.compile_pattern(pipeline.host_pattern))
    # What the cascade's match would otherwise work out for every pipeline
    # on every request (`Matcher.matches?/3`): the host pattern parsed, and
    # whether a condition names a `{{VARIABLE}}`.
    |> Map.put(:parsed_host, Pipelines.Matcher.parse_host_pattern(pipeline.host_pattern))
    |> Map.put(
      :condition_variables?,
      Alternera.Matching.needs_variables?(pipeline.conditions)
    )
    |> Map.merge(Runner.prepare(Flow.sections(pipeline), identity))
    |> Runner.with_parameter_schemas(identity)
  end

  # The changed request and, per applied pipeline, the execution row the
  # recorder writes. One implementation behind both entry points.
  #
  # `execution_time_us` is the whole engine window (host check, pipeline-list
  # lookup when interpreted, mode resolution, evaluation), not just the
  # evaluation `Pipelines.Evaluator` timed; it replaces
  # `pipeline_evaluation_time_us` on the request because that is what the
  # monitor shows per exchange. It is repeated on every row of a cascade.
  #
  # `summary` is format 2 (`"format" => 2`): `steps` is one entry per node
  # the request phase visited, in execution order: its step id, its `path`
  # and `section`, its plugin (or `type` for a container), its outcome
  # (`applied`, `unavailable`, `failed`, `skipped`,
  # `disabled`, `responded`, `branched`, `caught`, `called`), the plugin's
  # own summary, the error and its type, a choice's `branch`, a try's
  # `caught`, a call's nested `calls`, and, for a stored step loaded
  # leniently, the entries its plugin skipped (`skipped_entries`).
  # `match_ns` is the row's own: the time the cascade spent finding this
  # pipeline, from the start of matching or the previous match, the
  # pipelines passed over on the way included (`Pipelines.Evaluator`,
  # `Pipelines.Compiler`); nil for a run through `CallHarness` (an Async
  # step's, a trigger's), which no request matched. The
  # later phases add theirs (`Pipelines.StepOutcomes`). `answered_by`,
  # `error` (with its `cause`), `handled_by` (the On error that answered,
  # nil when none did) and `handlers` (every On error that ran, in order)
  # carry the cascade's answer or failure (`Runner.finish_cascade/2`); a
  # Implementation of own steps names the step that made its response in
  # `answered_by.step_id`. A failed step, or a failure that ended the
  # cascade, makes the row `success: false` and puts the failure in
  # `error_message`.
  #
  # Everything but the pipeline's own fields is the same for every row of a
  # request (both URLs included), so it is built once and each row fills in
  # its pipeline.
  defp with_execution_data(
         evaluated_request,
         applied_pipelines,
         request,
         tenant_id,
         execution_time_us
       ) do
    transformed_request =
      Map.put(evaluated_request, :pipeline_evaluation_time_us, execution_time_us)

    # The evaluator's own time, before the engine window replaces it.
    evaluation_time_us = evaluated_request[:pipeline_evaluation_time_us]

    {transformed_request,
     add_execution_data(applied_pipelines, request, transformed_request, %{
       tenant_id: tenant_id,
       execution_time_us: execution_time_us,
       evaluation_time_us: evaluation_time_us
     })}
  end

  defp add_execution_data([], _request, _transformed_request, _times), do: []

  defp add_execution_data(applied_pipelines, request, transformed_request, %{
         tenant_id: tenant_id,
         execution_time_us: execution_time_us,
         evaluation_time_us: evaluation_time_us
       }) do
    stop = transformed_request[:pipeline_result]

    summary = %{
      format: 2,
      steps: [],
      answered_by: answered_by(stop),
      error: stop_error(stop),
      handled_by: stop && Map.get(stop, :handled_by),
      cascaded: match?([_, _ | _], applied_pipelines),
      pipeline_order: 0,
      match_ns: nil,
      engine_time_us: execution_time_us,
      evaluation_time_us: evaluation_time_us,
      evaluation_mode: transformed_request[:pipeline_evaluation_mode],
      compiled_pipelines_version: transformed_request[:compiled_pipelines_version]
    }

    summary =
      case stop && Map.get(stop, :handlers) do
        handlers when is_list(handlers) -> Map.put(summary, :handlers, handlers)
        _none -> summary
      end

    execution_data = %{
      pipeline_id: nil,
      pipeline_revision: nil,
      tenant_id: tenant_id,
      request_id: request[:request_id],
      # Not a column: the row gets its exchange when it is saved
      # (`save_pipeline_executions/3`). Later phases' failure logs name
      # the exchange from it (`Pipelines.Runner`).
      exchange_id: request[:id],
      # Not a column either: the trace those logs carry (`Proxy.TraceContext`).
      trace_id: request[:trace_id] || request[:id],
      method: request[:method],
      original_url: build_url(request),
      transformed_url: build_url(transformed_request),
      conditions_matched: true,
      summary: summary,
      execution_time_us: execution_time_us,
      success: true,
      error_message: nil
    }

    Enum.with_index(applied_pipelines, fn pipeline, index ->
      outcomes = Map.get(pipeline, :step_outcomes, [])
      failure = Enum.find(outcomes, &(&1.outcome == :failed))
      ended = ended_error(pipeline)

      # The steps' entries are built when the exchange is recorded
      # (`StepOutcomes.build/1`), from the pipeline's `step_outcomes`.
      data = %{
        with_run_marks(execution_data, pipeline)
        | pipeline_id: pipeline.id,
          # The saved state it ran at: the interpreted cache's entry is the
          # record, a compiled one carries the revision it was compiled at
          # (nil in a version compiled before revisions).
          pipeline_revision: Map.get(pipeline, :revision),
          summary:
            %{
              summary
              | pipeline_order: index,
                match_ns: match_ns(pipeline)
            }
            |> with_consumed(pipeline)
            |> with_draft_mark(pipeline),
          success: is_nil(failure) and is_nil(ended),
          error_message: error_message(ended, failure)
      }

      Map.put(pipeline, :execution_data, StepOutcomes.defer(data))
    end)
  end

  # A run through `CallHarness` matched its catch-all caller, not a
  # request against the pipeline: no match time of its own.
  defp match_ns(%{call_harness?: true}), do: nil
  defp match_ns(pipeline), do: Map.get(pipeline, :match_ns)

  # A run through a trigger's, a message's or an Async step's harness
  # (`CallHarness.trigger_caller/3` and the callers built on it) is marked
  # `harness_run?`, and an inline Async scope's says which step's run it is
  # (`async_by`). Not columns: they decide which rows
  # `build_execution_records/4` writes for the run (`CalledExecutions`).
  defp with_run_marks(execution_data, pipeline) do
    execution_data
    |> put_mark(:harness_run?, Map.get(pipeline, :harness_run?) == true)
    |> put_mark(:async_by, Map.get(pipeline, :async_by))
  end

  defp put_mark(execution_data, _key, value) when value in [nil, false], do: execution_data
  defp put_mark(execution_data, key, value), do: Map.put(execution_data, key, value)

  # A source trigger's run of one message (`CallHarness.message_caller/4`):
  # its rows say which message it was (`PipelineExecution.consumed/1`).
  defp with_consumed(summary, %{consumed: %{} = consumed}),
    do: Map.put(summary, :consumed, consumed)

  defp with_consumed(summary, _pipeline), do: summary

  # A draft ran, not a saved revision (`PipelineExecution.draft_run?/1`).
  # `draft_save` is the number of the save it held, nil for unsaved changes.
  defp with_draft_mark(summary, %{draft_run?: true} = pipeline),
    do: Map.merge(summary, %{draft_run: true, draft_save: Map.get(pipeline, :draft_save)})

  defp with_draft_mark(summary, _pipeline), do: summary

  defp answered_by(%{status: :respond} = stop),
    do: %{pipeline_id: stop.handled_by || stop.pipeline_id, step_id: stop.step_id}

  defp answered_by(_stop), do: nil

  defp stop_error(%{error: %Error{} = error}), do: Error.summary(error)
  defp stop_error(_stop), do: nil

  # The failure that ended this pipeline's steps, if any.
  defp ended_error(%{result: %{status: :error, error: %Error{} = error}}), do: error
  defp ended_error(_pipeline), do: nil

  defp error_message(%Error{} = error, _failure), do: Error.row_message(error)

  defp error_message(nil, nil), do: nil
  defp error_message(nil, failure), do: "step #{failed_step(failure)}: #{failure.error}"

  # How `error_message` names the failed step: `rewrite-1 (rewrite)` (step
  # id, plugin id), or the plugin id alone for a step without a step id.
  defp failed_step(%{id: step_id, plugin: plugin}) when is_binary(step_id),
    do: "#{step_id} (#{plugin})"

  defp failed_step(%{plugin: plugin}), do: "#{plugin}"

  defp build_url(request) do
    HttpUtils.build_url(request)
  end

  @doc """
  What the recorder keeps of the applied pipelines for their execution
  rows: each pipeline's `id` and `execution_data`, nothing else. An applied
  pipeline carries its whole prepared form (the three sections with every
  step's module, prepared settings and contexts), which the rows never
  read; handing that to `ExchangeBuffer`, whose table copies the term in
  and out, and to the writing task, which copies it again, cost each
  exchange several copies of the tenant's pipeline definitions. A pipeline
  without execution data (a preview, an older payload) is left out, as
  `save_pipeline_executions/3` leaves it out. Idempotent.

  A step's summary can hold a secret reference it stamped with the
  exchange's token; the row keeps it as the setting writes it
  (`Pipelines.WireSecrets`). `unstamped: true` says the caller's pipelines
  are already free of the token: the recorder's are, its prepared request
  was unstamped whole, or held none (`WireSecrets.unstamp_exchange/2`), so
  they are not searched again.
  """
  @spec execution_rows([map()], keyword()) :: [%{id: term(), execution_data: map()}]
  def execution_rows(applied_pipelines, opts \\ [])

  def execution_rows(applied_pipelines, opts) when is_list(applied_pipelines) do
    unstamp = if Keyword.get(opts, :unstamped, false), do: & &1, else: &WireSecrets.unstamp_term/1

    for %{execution_data: %{} = data} = pipeline <- StepOutcomes.build(applied_pipelines) do
      %{id: Map.get(pipeline, :id), execution_data: unstamp.(data)}
    end
  end

  def execution_rows(_other, _opts), do: []

  @doc """
  Saves the pipeline executions of an exchange whose row is durable, so they
  carry its id. Its callers are the paths that did not build the records
  already (`HttpExchangeRecorder`'s direct insert, which may run on the
  connection process, and `ExchangeBuffer`'s salvage), so the building
  (`build_execution_records/3`, redaction included) runs in an unlinked
  task, which queues them on `Pipelines.ExecutionBuffer` or, without it,
  inserts them. Returns `RecordingTasks.start/1`'s `{:ok, pid}`.

  `opts`: `unstamped` (`execution_rows/2`), `redaction`, the exchange's
  `DataRedactor` scope (the tenant's alone when absent), and `outcome`, the
  exchange's response time and status every row carries
  (`Proxy.Interceptors.PipelineHook.exchange_outcome/1`).
  """
  def save_pipeline_executions(matching_pipelines, exchange_id, tenant_id, opts \\ [])

  def save_pipeline_executions(matching_pipelines, exchange_id, tenant_id, opts)
      when is_list(matching_pipelines) do
    # Only the rows cross into the task: the closure copies what it holds.
    rows = execution_rows(matching_pipelines, opts)
    redaction = Keyword.get(opts, :redaction)
    outcome = Keyword.get(opts, :outcome, %{})
    recorded_at_ms = Keyword.get(opts, :recorded_at_ms)

    RecordingTasks.start(fn ->
      records =
        rows
        |> build_execution_records(exchange_id, tenant_id, redaction)
        |> Enum.map(&Map.merge(&1, outcome))
        |> put_ids(exchange_id, recorded_at_ms)

      with true <- Pipelines.ExecutionBuffer.available?(),
           :ok <- Pipelines.ExecutionBuffer.enqueue(records) do
        :ok
      else
        _unbuffered -> insert_direct(records, exchange_id)
      end
    end)
  end

  def save_pipeline_executions(_, _, _, _), do: :ok

  defp put_ids(records, _exchange_id, nil), do: records
  defp put_ids(records, exchange_id, at_ms), do: PipelineHook.put_ids(records, exchange_id, at_ms)

  @doc """
  Writes one exchange's execution records (`build_execution_records/3`).
  With `Pipelines.ExecutionBuffer` running they are queued for its batched
  insert, `{:ok, :buffered}`; when it is not, or its table is gone, one
  unlinked task inserts them, `RecordingTasks.start/1`'s `{:ok, pid}` (tests
  monitor it instead of sleeping a guess at how long the write needs).
  `:ok` when there is nothing to write.
  """
  @spec save_execution_records([map()], String.t() | nil) ::
          :ok | {:ok, :buffered} | {:ok, pid()} | {:error, term()}
  def save_execution_records([], _exchange_id), do: :ok

  def save_execution_records(records, exchange_id) when is_list(records) do
    with true <- Pipelines.ExecutionBuffer.available?(),
         :ok <- Pipelines.ExecutionBuffer.enqueue(records) do
      {:ok, :buffered}
    else
      _unbuffered -> RecordingTasks.start(fn -> insert_direct(records, exchange_id) end)
    end
  end

  @doc """
  The `pipeline_executions` records of one exchange's applied pipelines
  (`execution_rows/2`), ready for `insert_all`: a fresh UUIDv7 id each, the
  summary redacted with `redaction`, the exchange's `DataRedactor` scope
  (the tenant's settings alone when nil). A variable one pipeline wrote from a
  response header is redacted as that header in every execution that shows
  it (`StepVars.header_marks/1`), so the records of one exchange are built
  together. A pipeline without execution data is left out. Each pipeline
  they called gets a record too, after theirs (`CalledExecutions.rows/1`);
  a run through a harness (a trigger's, a message's, an Async step's) has
  no record of the harness: the run is one record, its harness's call
  written as the pipeline's run, an inline Async scope's marked
  `summary.async_by`.
  """
  @spec build_execution_records(
          [map()],
          String.t() | nil,
          String.t(),
          Alternera.DataRedactor.Scope.t() | nil
        ) :: [map()]
  def build_execution_records(rows, exchange_id, tenant_id, redaction \\ nil)
      when is_list(rows) do
    redaction = redaction || tenant_id
    now = DateTime.utc_now()
    # The pipelines they called get rows of their own (`CalledExecutions`).
    # A run's harness gets none: the run is its call's row.
    rows = Enum.reject(rows, &CalledExecutions.harness_run?/1) ++ CalledExecutions.rows(rows)

    marks =
      rows
      |> Enum.map(&get_in(&1, [Access.key(:execution_data), Access.key(:summary)]))
      |> StepVars.header_marks()

    rows
    |> Enum.map(&build_execution_record(&1, exchange_id, tenant_id, redaction, now, marks))
    |> Enum.reject(&is_nil/1)
  end

  # Runs inside an unlinked task, so retrying with backoff blocks nothing.
  # Before the retry the bare insert_all raised a pool `queue_timeout`
  # straight through the task, and every pipeline execution for the exchange
  # vanished with it (docs/design/WS_RECORDER_DROP_RETHINK.md).
  defp insert_direct([], _exchange_id), do: :ok

  defp insert_direct(db_records, exchange_id) do
    case RecordingRetry.insert_with_retry("pipeline_executions", db_records, repo: traffic_repo()) do
      # Any {:ok, _} means the rows are in the table: insert_with_retry/3 counts
      # a conflict-skipped row as durable, so a replay is a no-op and not a
      # loss. The broadcast is still owed either way.
      {:ok, _count} ->
        Enum.each(db_records, fn record ->
          execution_written(record)
          broadcast_execution(record)
        end)

      # One row the database — or the client-side encoder — will never accept
      # must not take its batchmates with it. The buffered writers salvage a
      # poison batch row by row (RecordingRetry.handle_failed_batch/4); a
      # direct writer owes the same guarantee, and an exchange that matched
      # several pipelines routinely sends several rows.
      {:error, :poison, error} ->
        salvage_direct(db_records, exchange_id, error)

      {:error, class, error} ->
        RecordingRetry.log_lost_row(
          "[Pipelines.Engine]",
          "insert of #{length(db_records)} pipeline executions for exchange #{exchange_id}",
          class,
          error
        )
    end
  end

  # Insert one at a time so the good rows land and only the genuinely bad ones
  # are reported lost. Each row is broadcast only once it is durable. The loop
  # is RecordingRetry's (`salvage_direct/2`), the policy the buffers salvage a
  # poison batch with.
  defp salvage_direct(db_records, exchange_id, error) do
    Logger.warning(
      "[Pipelines.Engine] Bulk insert of #{length(db_records)} pipeline executions for exchange " <>
        "#{exchange_id} was rejected (#{Exception.message(error)}) — salvaging row-by-row"
    )

    by_id = Map.new(db_records, &{&1.id, &1})
    repo = traffic_repo()

    RecordingRetry.salvage_direct(Enum.map(db_records, &{&1.id, &1, nil}), %{
      table: "pipeline_executions",
      log_prefix: "[Pipelines.Engine]",
      insert: &RecordingRetry.insert_classified(&1, &2, repo: repo),
      row_subject: fn _id -> "insert of 1 pipeline executions for exchange #{exchange_id}" end,
      durable: fn id ->
        record = Map.fetch!(by_id, id)
        execution_written(record)
        broadcast_execution(record)
      end
    })

    :ok
  end

  @doc """
  The repo execution records are inserted through: `TrafficRepo`, or what
  `config :alternera, :traffic_repo` names. The writes run in unlinked
  tasks and in `Pipelines.ExecutionBuffer`, where a process-dictionary
  override (the `Timeline.repo/0` trick) cannot reach; tests point this at
  the sandboxed main `Repo` so the write is visible to the reads that
  assert on it. Same escape hatch as `:search_repo`.
  """
  @spec traffic_repo() :: module()
  def traffic_repo do
    Application.get_env(:alternera, :traffic_repo, TrafficRepo)
  end

  defp build_execution_record(pipeline, exchange_id, tenant_id, redaction, now, marks) do
    case Map.get(pipeline, :execution_data) do
      nil ->
        nil

      execution_data ->
        summary = StepVars.redact_summary(execution_data[:summary] || %{}, redaction, marks)
        # One walk over the steps for every figure (`StepOutcomes.costs/1`).
        costs = execution_costs(execution_data)

        %{
          id: Ecto.UUID.dump!(Uniq.UUID.uuid7()),
          tenant_id: Ecto.UUID.dump!(tenant_id),
          exchange_id: if(exchange_id, do: Ecto.UUID.dump!(exchange_id), else: nil),
          pipeline_id: dump_uuid(execution_data[:pipeline_id]),
          pipeline_revision: execution_data[:pipeline_revision],
          request_id: execution_data[:request_id],
          method: execution_data[:method],
          original_url: execution_data[:original_url],
          transformed_url: execution_data[:transformed_url],
          conditions_matched: execution_data[:conditions_matched],
          summary: summary,
          execution_time_us: execution_data[:execution_time_us],
          reductions: costs.reductions,
          outside_us: costs.outside_us,
          outside_kinds: costs.outside_kinds,
          step_time_us: costs.step_time_us,
          success: execution_data[:success],
          error_message: execution_data[:error_message],
          # The exchange's, put on by the writer (`save_pipeline_executions/4`,
          # `ExchangeBuffer`); present here so every row has the same keys.
          response_time_us: nil,
          status_code: nil,
          client_ref: nil,
          client_name: nil,
          usage_plan_id: nil,
          environment_id: nil,
          inserted_at: now
        }
    end
  end

  # The steps' costs, every phase's (`StepOutcomes.costs/1`: reductions,
  # own time, work outside the BEAM), as the record's columns; all nil for
  # execution data without steps (nothing ran that counted them).
  defp execution_costs(%{summary: %{steps: [_ | _]}} = execution_data) do
    costs = StepOutcomes.costs([%{execution_data: execution_data}])
    outside = costs.outside || %{us: nil, kinds: nil}

    %{
      reductions: costs.reductions,
      outside_us: outside.us,
      outside_kinds: outside.kinds,
      step_time_us: Enum.sum(Map.values(costs.time))
    }
  end

  defp execution_costs(_execution_data),
    do: %{reductions: nil, outside_us: nil, outside_kinds: nil, step_time_us: nil}

  defp dump_uuid(nil), do: nil
  defp dump_uuid(uuid) when is_binary(uuid), do: Ecto.UUID.dump!(uuid)

  @doc """
  Counts a durable execution record (`build_execution_records/3`) for the
  metrics: `[:alternera, :pipelines, :execution, :written]` with its
  tenant and pipeline (`Telemetry.PerformanceMetrics`). Called wherever a
  row becomes durable, buffered (`Pipelines.ExecutionBuffer`) or not, so a
  row counts once it is in the table and never before.
  """
  @spec execution_written(map()) :: :ok
  def execution_written(db_record) do
    :telemetry.execute(
      [:alternera, :pipelines, :execution, :written],
      %{count: 1},
      %{
        tenant_id: Ecto.UUID.load!(db_record.tenant_id),
        pipeline_id: load_uuid(db_record.pipeline_id)
      }
    )
  end

  @doc """
  Puts a durable execution record (`build_execution_records/3`) on its
  tenant's `:pipeline_executions` stream, with its ids as strings.
  """
  @spec broadcast_execution(map()) :: :ok
  def broadcast_execution(db_record) do
    execution = %{
      db_record
      | id: Ecto.UUID.load!(db_record.id),
        tenant_id: Ecto.UUID.load!(db_record.tenant_id),
        exchange_id: load_uuid(db_record.exchange_id),
        pipeline_id: load_uuid(db_record.pipeline_id)
    }

    execution =
      execution
      |> Map.put(:usage_plan_id, load_uuid(Map.get(db_record, :usage_plan_id)))
      |> Map.put(:environment_id, load_uuid(Map.get(db_record, :environment_id)))

    tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(execution.tenant_id)
    stream_type = Alternera.StreamTypes.pipeline_executions(tenant_id_str)

    Alternera.StreamBuffer.add_message(
      stream_type,
      {:pipeline_execution, execution},
      %{tenant_id: tenant_id_str}
    )

    :ok
  end

  defp load_uuid(nil), do: nil
  defp load_uuid(uuid), do: Ecto.UUID.load!(uuid)
end
