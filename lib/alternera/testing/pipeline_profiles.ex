defmodule Alternera.Testing.PipelineProfiles do
  @moduledoc """
  The pipeline profiles of the load harness: named sets of pipelines the
  load test installs on the load tenant before a run and disables after it,
  so the same traffic is measured with and without pipeline work and in
  both evaluation modes (spec 047, FR-062 to FR-068).

  Called over RPC from `load_test/load_test.exs` and `run_load_test.sh`
  (like `LoadTestProbe`); it lives in `lib/` because a closure from an
  `.exs` script cannot run on a remote node.

  A profile is a set of pipelines shaped like a real tenant's: one per
  route of the load traffic (`/fast`, `/json`, `/list`, `/medium`, `/small`,
  `/payload`, `/upload`),
  each naming the exact host the run's traffic goes to (`host:` in the
  options of `install/4`: the mock's host at the forward door, the
  reverse site's at the reverse door) and its route as a path condition.
  Each pipeline is named `LOADTEST PROFILE <profile> <part> <route>` and is
  created with the system actor, at the default priority (100).

  Every profile but `none` also installs neighbours, active pipelines that
  never match the load traffic, as a real tenant has pipelines for its
  other APIs: 12 on the run's host under `/api/v1/<resource>`
  (a path and a method condition the matcher checks) and 12 on
  other hosts (`svc-<n>.example.com`, which the host lookup rules out),
  all at priority 50, so they are tried first. `neighbours:` in the
  options of `install/4` sets how many (24 unless given, half of each
  kind); they are named `LOADTEST PROFILE neighbour <n>`.
  `install/4` first disables every such pipeline, then puts the profile's
  pipelines in place by name: one that exists from an earlier run is
  updated to the definition and enabled again, keeping its id, and only a
  name not seen before is created. It then applies the mode and
  invalidates the tenant's pipeline caches. `remove_all/1` ends a run by
  disabling them. Nothing is deleted, so a pipeline keeps one id across
  runs: the pipeline executions every run recorded (which hold only the
  pipeline id) resolve to a name and an Edit link in the Pipeline
  Executions modal, and the Metrics tab's per-pipeline table adds up a
  profile's runs under one row instead of one row per run. The tenant
  holds at most one pipeline per profile, part and route, plus the
  neighbours, all of them disabled but the installed profile's. It deletes the `LOADTEST_KEY` variable of the
  `secrets` profile and the `LOADTEST PROFILE caller` proxy user the
  `request_step` profile acts as, and leaves the tenant interpreted. A
  disabled pipeline matches nothing: the interpreted cache lists enabled
  pipelines only, and the compiler drops disabled ones.

  Both calls change the tenant, so both are refused with
  `{:error, :test_mode_disabled}` unless `:test_mode_enabled` is on, the
  switch that guards `/api/test/*`. Errors are logged and returned.

  ## The body profiles

  Every body the load harness sends or its mock answers is a JSON array,
  so the body profiles rewrite it, on the request (a POST, PUT or PATCH; a GET
  or DELETE has no body there, and the request step is skipped) and on the
  response (every method). Each produces the same body, streamed or held,
  so a run compares only how the body goes through:

    * `transform:stream`: Prepend `[{"lt":"req"},` and Append `]`, so
      `[r1,r2]` becomes `[{"lt":"req"},[r1,r2]]` (`"res"` on the response).
      Prepend and Append stream.
    * `transform:full`: the same body by two Regex replaces, which hold it;
      no body limit, so a large one is spooled.
    * `script:stream`: a Script with `each` sets `"lt": "req"` (`"res"`) on
      every record; it streams.
    * `script:full`: the same by `json.decode` of the whole body, a loop and
      `json.encode`; it holds, with no body limit.
    * `javascript:full`: the same in a JavaScript step, by `JSON.parse`,
      a loop and `JSON.stringify`; it holds, with no body limit and a
      Body × memory limit.
    * `wasm:full`: the same in a WebAssembly module step running the
      Rust example module `json_transform.wasm`
      (`alternera_plugin_wasm_module/guest/json-transform` in alternera-wasm),
      configured `{"set": {"lt": "req"}}`; it holds the body and writes
      each record as it reads it, with a Body × memory limit. The install stores the module for the
      tenant first, as an upload into the step would (its checks and
      compile), and is refused while the WebAssembly module plugin is not
      installed (`:experimental_plugins` off).

    * `lua54:full`: the same in a Lua 5.4 step, by `json.decode`, a loop
      and `json.encode`; it holds, with no body limit and a Body × memory
      limit. Lua 5.4 runs as a WebAssembly guest, as JavaScript does;
      `script:full` is the same Lua on the node's own interpreter.

  The JavaScript and WebAssembly steps run in a guest whose memory is held
  to the node's ceiling per call (`max_memory_mib`, 128 MiB by default).
  JavaScript holds about ten times the body, so the load harness's shared
  large table, which every profile runs, stops at 8 MiB; under its stress
  tables these two keep that table.

  `large_body:request` holds the request body for a Request step and sends
  it on unchanged.

  ## The language-step profiles

  What a language step costs apart from its body: `script:trivial`,
  `javascript:trivial` and `lua54:trivial` run one step per side that
  returns `1` into a variable, on the head (`reads_body: false`), so a run
  measures the call itself: an instance, the request frame, the result.

  The guest steps (`javascript:*`, `lua54:*`, `wasm:full`) run on the
  framework's WebAssembly runtime, which the install chooses: the profile
  as named runs on the port runtime, the default, in pooled OS processes
  of the framework's host program, and the same name with `@wasmex`
  (`javascript:full@wasmex`, `lua54:trivial@wasmex`, `wasm:full@wasmex`,
  ...) runs on wasmex, inside the node, so a pair of runs compares the two
  on the same steps. The install sets the framework's `:runtime`
  application env, and `remove_all/1` (or a profile without guest steps)
  puts back the value it found. A `@wasmex` profile's pipelines are named
  with ` wasmex` after the step kind, so the two runs' executions keep
  apart. The host program must be on the node (the images carry it, `mix
  alternera.wasm_host` builds it); without it every step of a plain guest
  run fails, as its log says.

  ## The JSON index profiles

  Three profiles that differ only in the body's JSON index
  (`Plugin.JsonDoc`, the pipeline's `request_body_index` and
  `response_body_index`), so a run measures what parsing a body once per
  exchange saves against parsing it for every step that reads a path. On
  each side (the request side of a POST, PUT or PATCH; the response side
  of every method), four Set steps each read one record's `id` out of the
  body into a variable (`0.id`, `50.id`, `99.id`, `1000.id`; a record past
  the end gives `""`). Nothing reads the variables: a header written from
  them would go out with the head, before the body steps run. The bodies of
  64 KiB or more go through the index (`/medium` at `-P medium`, every
  `-P large` payload); smaller ones are decoded whole by each step in all
  three. No body limit, so a large body is spooled.

    * `json_index:auto`: both index attributes left at `auto`: the first
      Set step builds the index and the three after it read through it.
    * `json_index:off`: both attributes `off`: every Set step scans the
      body again.
    * `json_index:always`: both attributes `always`: the index is built
      before the first Set step.
    * `json_write:auto` and `json_write:off`: `json_index:auto` and
      `json_index:off` with one more Set step first on each side, writing
      `"lt"` and `"lu"` into record 0 (`Plugin.JsonDoc` edits): under
      `auto` the four reads go through the edited document.

  ## The Validate profiles

  One Validate JSON step on each side checks the body against a schema
  with `on_invalid: continue`, so a body that is not an array of records,
  or not JSON, is recorded as invalid and goes on; a run measures what
  checking a held (spooled) body costs. Both schemas say every record is
  an object whose `id` is an integer, and agree on every body but a bare
  `null`, which only `validate:whole` refuses. No body limit, so a large
  body is spooled and the step is handed it unread (`json_doc: true`).

    * `validate:split`: `items` and `properties` only, which
      `JsonSchema.validate_doc/3` checks one record at a time through the
      body's document, never decoding it whole.
    * `validate:whole`: the same with `not: {type: null}` beside it, a
      keyword the splitter does not take: the body is read and decoded
      whole, under a claim, as every check did before the document.

  ## The Script JSON profiles

  One Script step on each side sets `"lt"` on the body's first record and
  returns the body, so a run compares the two ways a script edits a JSON
  body. No body limit, so a large body is spooled.

    * `script_json:decode`: `json.decode` of the body string, the change,
      and `json.encode`: the body is read whole into the script, and the
      whole body is encoded again.
    * `script_json:json`: the change on `res.json` (`req.json`) and
      `return res.json`: the body is read through its JSON document, over
      its file when spooled, and only the changed record is written
      (`Script.JsonEdits`).

  ## The response-cache profiles

  A pair that differs only in the cache (spec 062), so a run measures what
  a response-cache hit costs against going upstream every time:

    * `upstream`: an Implementation of one Upstream step and nothing else;
    * `response_cache`: the same Upstream inside a cache container with
      the default key (`${method} ${host} ${path}?${query}`) and a 300 s
      time to live. The load traffic repeats a few URLs, so after the
      first request of each, a GET is answered from the cache and the
      mock is not called; a POST, PUT, PATCH or DELETE bypasses it.

  ## The secret profiles

  Two profiles write the tenant secret `LOADTEST_KEY` (a fresh value per
  install) into the exchange, so a run measures what a stamped reference
  costs (`Proxy.ExchangeMetadata`'s `secrets`: the exchange is searched for
  the token where it is kept or shown, and the value goes in only at the
  upstream write) against the same traffic without one:

    * `secrets`: a Rewrite sets the request header `X-Loadtest-Key` and
      adds the query parameter `lkey`;
    * `secrets:body`: Transforms Prepend `[{"lk":"{{secret.LOADTEST_KEY}}"},`
      and Append `]` on the request body (a POST, PUT or PATCH) and on the
      response body, both streamed. The upstream gets the value; the
      client gets the reference, never the value.

  ## The traffic a profile reacts to

  The load clients send these headers, so the profiles do work on most of
  the requests but not on all:

    * `x-loadtest-branch: a | b | c`: picks the `branching` profile's
      branch (anything else takes `otherwise`).
    * `x-loadtest-fail: 1`: makes the `branching` profile's Fail step fire
      (the client sets it on 1 request in 10); its catch sets a header and
      carries on.

  ## The `request_step` profile's service

  A Request step names its host in the settings, so the profile calls
  `http://localhost:9999/health`, the first port of the load test's
  cleartext mock server. A run against another mock port passes
  `service_url:` in the options of `install/4`. `/health` is no route of
  the profile, so the call, which goes out through the forward side of the
  same tenant, matches none of its pipelines. A Respond step then answers
  the client with the call's status, so the load request itself never goes
  upstream: each one costs one Request-step call and nothing more.

  The `large_body:request` profile (L-7) has a Request step send the held
  request body, spooled to a file past the spool threshold, to the same
  mock's `/upload/service`, which hashes it; the step's own call is kept
  out of the profile's pipeline by a path condition.
  """

  require Logger
  require Ash.Query

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.UserTenantMembership
  alias Alternera.Pipelines
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Runtime
  alias Alternera.Pipelines.Storage
  alias Alternera.ScopedEnv
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.Testing.Variable

  @name_prefix "LOADTEST PROFILE"
  # The profiles whose steps work on bodies: the tenant's
  # `body_transformations_enabled` is on for them and off for the others, so
  # a run measures what its profile says (a body step on a tenant with it
  # off cannot read the body: under the default `over_limit: refuse` it
  # fails `body_unavailable`, "body transformations are off for this
  # tenant").
  @body_profiles ~w(transform:stream transform:full script:stream script:full javascript:full
                   lua54:full wasm:full javascript:full@wasmex lua54:full@wasmex wasm:full@wasmex
                   large_body:request
                   secrets:body json_index:auto json_index:off json_index:always
                   json_write:auto json_write:off validate:split validate:whole
                   script_json:decode script_json:json)
  @caller_name "#{@name_prefix} caller"

  # The script profiles' sources, per side (`"req"` or `"res"`): the stream
  # one is called per record of the root array, the full one reads the whole
  # body, so it holds it. Both set the same field on every record.
  @each_source """
  function each(record)
    record.lt = "MARK"
    return record
  end
  """

  @full_source """
  local records = json.decode(BODY)

  for _, record in ipairs(records) do
    record.lt = "MARK"
  end

  return json.encode(records)
  """
  # `javascript:full`'s source, per side: the same as `@full_source` in
  # JavaScript. A GET or DELETE has no request body: the step leaves it.
  @javascript_full_source """
  if (!BODY) return
  const records = JSON.parse(BODY)

  for (const record of records) {
    record.lt = "MARK"
  }

  return JSON.stringify(records)
  """

  # `lua54:full`'s source, per side: `script:full`'s Lua, for the Lua 5.4
  # guest. A GET or DELETE has no request body: the step leaves it.
  @lua54_full_source """
  if not BODY or BODY == "" then return end
  local records = json.decode(BODY)

  for _, record in ipairs(records) do
    record.lt = "MARK"
  end

  return json.encode(records)
  """

  # The profiles whose steps run in a WebAssembly guest, on the runtime
  # the install picks: the port runtime as named, wasmex with `@wasmex`.
  @guest_profiles ~w(javascript:trivial javascript:full lua54:trivial lua54:full wasm:full)
  @wasmex_suffix "@wasmex"
  @wasm_app :alternera_plugin_wasm_framework
  # The `:runtime` the first guest-profile install found, put back by
  # `remove_all/1` and by a profile without guest steps.
  @runtime_key {__MODULE__, :wasm_runtime}

  @default_neighbours 24
  @profile_priority 100
  @neighbour_priority 50
  @neighbour_resources ~w(orders customers invoices products users payments carts shipments
                          reviews inventory coupons reports)

  # The routes the load clients and the mock use; a profile has a pipeline
  # for each. `/health` is left out: it is the Request step's service.
  @routes ~w(/fast /json /list /medium /small /payload /upload)
  @default_host "localhost"
  @secret_key "LOADTEST_KEY"
  @default_service_url "http://localhost:9999/health"

  @profiles ~w(none headers transform:stream transform:full script:stream script:full
               script:trivial javascript:trivial javascript:full lua54:trivial lua54:full
               wasm:full branching request_step secrets secrets:body
               large_body:request upstream
               response_cache json_index:auto json_index:off json_index:always json_write:auto
               json_write:off validate:split validate:whole script_json:decode
               script_json:json) ++
              Enum.map(@guest_profiles, &(&1 <> @wasmex_suffix))

  # The records the JSON index profiles read, one per Set step: the first,
  # two inside a 100-record body (`/medium`) and one inside a 1 MiB payload
  # of 1 KiB records only.
  @json_index_records [0, 50, 99, 1000]

  # How long `install/4` waits for the engine to store the new profile's
  # pipeline list before it turns body transformations off.
  @new_list_wait_ms 30_000
  # The fields the JSON write profiles write: both into the first record,
  # the one every array body has (a record past the end is a step error).
  @json_write_fields ["0.lt", "0.lu"]

  @type mode :: :interpreted | :compiled | String.t()

  @doc "The profile names `install/4` takes."
  @spec profiles() :: [String.t()]
  def profiles, do: @profiles

  @doc """
  Installs `profile` on the tenant in `mode` (`"interpreted"` or
  `"compiled"`, or the atom).

  Disables the tenant's `LOADTEST PROFILE` pipelines first, then updates
  the profile's pipelines that exist by name and creates the rest, so a
  pipeline keeps its id from run to run and names never collide. The
  tenant's body transformations go on before a profile with body steps
  writes its pipelines, and off for one without only once the engine has
  stored the new pipeline list, so the previous profile's body steps never
  run with them off.

  Returns the ids of the pipelines it created and the compiled version it
  activated (nil in interpreted mode). Options: `service_url:` for the
  `request_step` profile; `record_execution: false` compiles the version
  with execution recording off (`Pipelines.Compiler.record_execution_option/1`),
  so the run writes no `pipeline_executions` rows — compiled mode only,
  since interpreted evaluation always records.
  """
  @spec install(String.t(), String.t(), mode(), keyword()) ::
          {:ok, %{pipeline_ids: [String.t()], compiled_version: integer() | nil}}
          | {:error, term()}
  def install(tenant_id, profile, mode, opts \\ []) do
    with :ok <- test_mode(),
         {:ok, profile} <- check_profile(profile),
         {:ok, mode} <- check_mode(mode),
         # Before anything is created: a refusal later leaves the profile installed.
         :ok <- check_record_execution(mode, Keyword.get(opts, :record_execution, true)),
         body? = profile in @body_profiles,
         :ok <- disable_pipelines(tenant_id),
         :ok <- remove_support(tenant_id),
         {base, opts} = put_wasm_runtime(profile, opts),
         {:ok, ids} <- create_with_transformations(tenant_id, base, body?, opts),
         {:ok, version} <- apply_mode(tenant_id, mode, opts),
         :ok <- if(body?, do: :ok, else: turn_body_transformations_off(tenant_id)) do
      {:ok, %{pipeline_ids: ids, compiled_version: version}}
    else
      {:error, reason} = error ->
        Logger.error(
          "PipelineProfiles: installing #{inspect(profile)} (#{inspect(mode)}) on tenant " <>
            "#{tenant_id} failed: #{inspect(reason)}"
        )

        # The profile's pipelines are off again: neither is its runtime.
        restore_wasm_runtime()
        error
    end
  end

  @doc """
  Disables every `LOADTEST PROFILE` pipeline of the tenant (they are kept,
  so recorded executions still name them), deletes the `LOADTEST_KEY`
  variable and the `LOADTEST PROFILE caller` proxy user, puts the tenant
  back into interpreted mode, the WebAssembly runtime back to what the
  first guest profile found, and clears its pipeline caches.
  """
  @spec remove_all(String.t()) :: :ok | {:error, term()}
  def remove_all(tenant_id) do
    with :ok <- test_mode(),
         :ok <- disable_pipelines(tenant_id),
         :ok <- remove_support(tenant_id),
         {:ok, nil} <- apply_mode(tenant_id, :interpreted, []) do
      restore_wasm_runtime()
      :ok
    else
      {:error, reason} = error ->
        Logger.error(
          "PipelineProfiles: removing the profiles of tenant #{tenant_id} failed: " <>
            inspect(reason)
        )

        error
    end
  end

  # A guest profile picks the framework's runtime (the moduledoc's
  # "language-step profiles"); any other puts back what the first guest
  # profile found. Answers the profile without its runtime suffix, and
  # the options with the pipeline-name suffix of a `@wasmex` run.
  defp put_wasm_runtime(profile, opts) do
    case String.split(profile, @wasmex_suffix) do
      [base, ""] ->
        set_wasm_runtime(:wasmex)
        {base, Keyword.put(opts, :name_suffix, " wasmex")}

      [base] when base in @guest_profiles ->
        set_wasm_runtime(:port)
        {base, opts}

      [base] ->
        restore_wasm_runtime()
        {base, opts}
    end
  end

  defp set_wasm_runtime(runtime) do
    if :persistent_term.get(@runtime_key, :unset) == :unset,
      do: :persistent_term.put(@runtime_key, Application.get_env(@wasm_app, :runtime))

    Application.put_env(@wasm_app, :runtime, runtime)
  end

  defp restore_wasm_runtime do
    case :persistent_term.get(@runtime_key, :unset) do
      :unset ->
        :ok

      nil ->
        Application.delete_env(@wasm_app, :runtime)
        :persistent_term.erase(@runtime_key)

      runtime ->
        Application.put_env(@wasm_app, :runtime, runtime)
        :persistent_term.erase(@runtime_key)
    end

    :ok
  end

  # A profile whose installing fails partway is not left half installed:
  # every profile pipeline is disabled again (the failure itself is logged
  # by `install/4`). The tenant's profile pipelines by name go in `opts`, so
  # each definition updates its pipeline instead of creating another.
  defp create_profile_or_undo(tenant_id, profile, opts) do
    with {:ok, existing} <- profile_pipelines_by_name(tenant_id),
         opts = Keyword.put(opts, :existing, existing),
         {:ok, ids} <- create_profile(tenant_id, profile, opts),
         {:ok, neighbour_ids} <- create_neighbours(tenant_id, profile, opts) do
      {:ok, ids ++ neighbour_ids}
    else
      {:error, _reason} = error ->
        _ = disable_pipelines(tenant_id)
        _ = remove_support(tenant_id)
        error
    end
  end

  # A profile with body steps turns body transformations on before it writes
  # its pipelines (`turn_body_transformations_off/1` says why); a create that
  # fails puts the tenant's earlier value back, as it found it.
  defp create_with_transformations(tenant_id, profile, false, opts),
    do: create_profile_or_undo(tenant_id, profile, opts)

  defp create_with_transformations(tenant_id, profile, true, opts) do
    with {:ok, previous} <- body_transformations(tenant_id),
         :ok <- put_body_transformations(tenant_id, true) do
      case create_profile_or_undo(tenant_id, profile, opts) do
        {:ok, _ids} = created ->
          created

        {:error, _reason} = error ->
          restore_body_transformations(tenant_id, previous)
          error
      end
    end
  end

  defp body_transformations(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} -> {:ok, tenant.body_transformations_enabled}
      {:error, reason} -> {:error, {:body_transformations, reason}}
    end
  end

  defp restore_body_transformations(_tenant_id, true), do: :ok

  defp restore_body_transformations(tenant_id, previous) do
    case put_body_transformations(tenant_id, previous) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "PipelineProfiles: putting body transformations of tenant #{tenant_id} back to " <>
            "#{inspect(previous)} failed: #{inspect(reason)}"
        )
    end
  end

  defp profile_pipelines_by_name(tenant_id) do
    case Ash.read(Pipeline, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, pipelines} ->
        {:ok,
         for(
           pipeline <- pipelines,
           String.starts_with?(pipeline.name, @name_prefix),
           into: %{},
           do: {pipeline.name, pipeline}
         )}

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot list pipelines: #{inspect(error)}")
        {:error, {:list_pipelines, error}}
    end
  end

  # Body transformations go on before a profile with body steps writes its
  # pipelines, and off only once the engine stores the next profile's list.
  # Under load a read of the tenant's pipelines can take past the engine's
  # 2,000 ms, and the engine then serves the list it served last
  # (`Pipelines.Engine`): the previous profile's, whose body steps found
  # transformations off and failed `body_unavailable` (2,081 executions in
  # 3 s of the `json-index` preset on 2026-11-22). A list stored after
  # `apply_mode/3` cleared the cache is the new one, and every later
  # fallback serves it.
  defp turn_body_transformations_off(tenant_id) do
    deadline = System.monotonic_time(:millisecond) + @new_list_wait_ms

    with :ok <- await_new_list(tenant_id, deadline) do
      put_body_transformations(tenant_id, false)
    end
  end

  defp await_new_list(tenant_id, deadline) do
    _ = Pipelines.Engine.read_tenant_pipelines(tenant_id)

    cond do
      is_list(Pipelines.Engine.cached_pipelines(tenant_id)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.error(
          "PipelineProfiles: the pipelines of tenant #{tenant_id} were not read within " <>
            "#{@new_list_wait_ms}ms; body transformations stay on"
        )

        {:error, :pipelines_not_read}

      true ->
        Process.sleep(50)
        await_new_list(tenant_id, deadline)
    end
  end

  defp put_body_transformations(tenant_id, enabled?) do
    with {:ok, tenant} <- Ash.get(Tenant, tenant_id, authorize?: false),
         {:ok, tenant} <-
           Tenant.update(tenant, %{body_transformations_enabled: enabled?}, authorize?: false) do
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      :ok
    else
      {:error, reason} -> {:error, {:body_transformations, reason}}
    end
  end

  ## Checks

  defp test_mode do
    if ScopedEnv.get(:test_mode_enabled, false) == true do
      :ok
    else
      Logger.warning("PipelineProfiles: refused, :test_mode_enabled is off")
      {:error, :test_mode_disabled}
    end
  end

  defp check_profile(profile) when profile in @profiles, do: {:ok, profile}
  defp check_profile(profile), do: {:error, {:unknown_profile, profile}}

  defp check_mode(mode) when mode in ["interpreted", :interpreted], do: {:ok, :interpreted}
  defp check_mode(mode) when mode in ["compiled", :compiled], do: {:ok, :compiled}
  defp check_mode(mode), do: {:error, {:unknown_mode, mode}}

  ## Mode

  # Interpreted: no active compiled version. Compiled: compile
  # synchronously and activate that version. Both are what
  # `TestController.deactivate_compiled/2` and `compile_and_activate/2` do.
  # The caches are cleared FIRST in compiled mode: the clearing unloads the
  # tenant's compiled module, and it must not undo the activation.
  # `Storage.set_active_version/2` logs its own failure; a mode it could not
  # set fails the install or removal, which `install/4` and `remove_all/1`
  # log with the profile.
  defp apply_mode(tenant_id, :interpreted, _opts) do
    with {:ok, _status} <- set_active_version(tenant_id, nil) do
      invalidate_caches(tenant_id)
      {:ok, nil}
    end
  end

  defp apply_mode(tenant_id, :compiled, opts) do
    invalidate_caches(tenant_id)

    compiler_options = %{record_execution: Keyword.get(opts, :record_execution, true)}

    with :ok <-
           CompilationSupervisor.compile_tenant(tenant_id,
             async: false,
             compiler_options: compiler_options
           ),
         {:ok, %{module_version: version}} when is_integer(version) <-
           Storage.get_compilation_status(tenant_id),
         {:ok, _status} <- set_active_version(tenant_id, version) do
      Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
      Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
      Pipelines.Engine.clear_cache(tenant_id)
      {:ok, version}
    else
      {:ok, status} -> {:error, {:no_compiled_version, status}}
      {:error, {:active_version, _reason}} = error -> error
      {:error, reason} -> {:error, {:compile_failed, reason}}
    end
  end

  # Interpreted evaluation always records (`Pipelines.Evaluator`); a run that
  # asks for no execution rows there would silently get them.
  defp check_record_execution(:interpreted, false), do: {:error, :interpreted_always_records}
  defp check_record_execution(_mode, _record?), do: :ok

  defp set_active_version(tenant_id, version) do
    case Storage.set_active_version(tenant_id, version) do
      {:ok, status} -> {:ok, status}
      {:error, reason} -> {:error, {:active_version, reason}}
    end
  end

  # The same clearing `SystemController.invalidate_pipelines_cache/2` does.
  defp invalidate_caches(tenant_id) do
    Pipelines.Engine.clear_cache(tenant_id)
    Pipelines.Evaluator.invalidate_host_pipelines_cache(tenant_id)
    Pipelines.Evaluator.invalidate_eval_mode_cache(tenant_id)
    Runtime.unload_module(tenant_id)

    try do
      :ets.delete(:pipelines_cache, {tenant_id, :pipelines})
      :ets.delete(:pipelines_cache, tenant_id)

      :ets.select_delete(:pipelines_cache, [
        {{{:"$1", :host_has_pipelines, :_}, :_}, [{:==, :"$1", tenant_id}], [true]}
      ])
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  ## Removal

  # Kept, not deleted: the pipeline executions of the run hold only the
  # pipeline id. The update action clears the pipeline caches; a disabled
  # pipeline is out of `list_enabled_pipelines_by_tenant` (interpreted) and
  # the compiler's `enabled != false` filter (compiled).
  defp disable_pipelines(tenant_id) do
    each_profile_pipeline(tenant_id, fn
      %{enabled: false} ->
        :ok

      pipeline ->
        case Ash.update(pipeline, %{enabled: false}, actor: SystemActor.new(), tenant: tenant_id) do
          {:ok, _pipeline} ->
            :ok

          {:error, error} ->
            Logger.error(
              "PipelineProfiles: cannot disable pipeline #{pipeline.name}: #{inspect(error)}"
            )

            {:error, {:disable_pipeline, pipeline.name, error}}
        end
    end)
  end

  defp each_profile_pipeline(tenant_id, fun) do
    case Ash.read(Pipeline, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, pipelines} ->
        pipelines
        |> Enum.filter(&String.starts_with?(&1.name, @name_prefix))
        |> each_ok(fun)

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot list pipelines: #{inspect(error)}")
        {:error, {:list_pipelines, error}}
    end
  end

  defp remove_support(tenant_id) do
    with :ok <- remove_variable(tenant_id) do
      remove_caller(tenant_id)
    end
  end

  defp remove_variable(tenant_id) do
    query = Ash.Query.filter(Variable, key == ^@secret_key)

    case Ash.read(query, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, variables} ->
        each_ok(variables, fn variable ->
          case Ash.destroy(variable, actor: SystemActor.new(), tenant: tenant_id) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.error("PipelineProfiles: cannot delete #{@secret_key}: #{inspect(error)}")
              {:error, {:delete_variable, error}}
          end
        end)

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot look up #{@secret_key}: #{inspect(error)}")
        {:error, {:read_variable, error}}
    end
  end

  # `:destroy_minted_test_identity`, not `:destroy`: the caller served
  # traffic during the run, which the guarded `:destroy` refuses.
  defp remove_caller(tenant_id) do
    query = Ash.Query.filter(ProxyUser, display_name == ^@caller_name)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, users} ->
        each_ok(users, fn user ->
          case Ash.destroy(user,
                 action: :destroy_minted_test_identity,
                 authorize?: false,
                 tenant: tenant_id
               ) do
            :ok ->
              :ok

            {:error, error} ->
              Logger.error("PipelineProfiles: cannot delete the caller: #{inspect(error)}")
              {:error, {:delete_caller, error}}
          end
        end)

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot look up the caller: #{inspect(error)}")
        {:error, {:read_caller, error}}
    end
  end

  defp each_ok(list, fun) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  ## Creation

  defp create_profile(_tenant_id, "none", _opts), do: {:ok, []}

  defp create_profile(tenant_id, profile, opts) when profile in ["secrets", "secrets:body"] do
    with :ok <- create_secret(tenant_id) do
      create_all(tenant_id, definitions(profile, nil, opts), opts)
    end
  end

  defp create_profile(tenant_id, profile, opts)
       when profile in ["request_step", "large_body:request"] do
    with {:ok, caller} <- create_caller(tenant_id) do
      create_all(tenant_id, definitions(profile, caller, opts), opts)
    end
  end

  defp create_profile(tenant_id, "wasm:full", opts) do
    with {:ok, digest} <- store_wasm_module(tenant_id) do
      create_all(tenant_id, wasm_full(digest), opts)
    end
  end

  defp create_profile(tenant_id, profile, opts),
    do: create_all(tenant_id, definitions(profile, nil, opts), opts)

  # Each definition becomes one pipeline per route, on the run's host; a
  # `@wasmex` run's names carry ` wasmex` after the definition's.
  defp create_all(tenant_id, definitions, opts) do
    host = Keyword.get(opts, :host, @default_host)
    suffix = Keyword.get(opts, :name_suffix, "")

    definitions
    |> Enum.flat_map(fn {name, sections} ->
      for route <- @routes do
        conditions = [path_starts_with(route) | Map.get(sections, :conditions, [])]

        {"#{name}#{suffix} #{route}",
         Map.merge(sections, %{conditions: conditions, host_pattern: host})}
      end
    end)
    |> Enum.reduce_while({:ok, []}, fn {name, sections}, {:ok, ids} ->
      case put_pipeline(tenant_id, name, sections, opts) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      {:error, _} = error -> error
    end
  end

  # The baseline stays without pipelines. Half the neighbours are on the
  # run's host (the matcher checks their path and method), half on other
  # hosts (the host lookup passes them by); none ever matches the traffic.
  defp create_neighbours(_tenant_id, "none", _opts), do: {:ok, []}

  defp create_neighbours(tenant_id, _profile, opts) do
    host = Keyword.get(opts, :host, @default_host)
    count = Keyword.get(opts, :neighbours, @default_neighbours)

    1..count//1
    |> Enum.map(fn n -> {"neighbour #{n}", neighbour(n, host)} end)
    |> Enum.reduce_while({:ok, []}, fn {name, sections}, {:ok, ids} ->
      case put_pipeline(tenant_id, name, sections, opts) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      {:error, _} = error -> error
    end
  end

  defp neighbour(n, host) do
    resource = Enum.at(@neighbour_resources, rem(n - 1, length(@neighbour_resources)))
    step = set_header("X-Loadtest-Neighbour", Integer.to_string(n))

    if rem(n, 2) == 1 do
      %{
        host_pattern: host,
        priority: @neighbour_priority,
        conditions: [
          path_starts_with("/api/v1/#{resource}"),
          %{"type" => "method", "value" => ~w(GET POST)}
        ],
        on_receive: [step]
      }
    else
      %{
        host_pattern: "svc-#{n}.example.com",
        priority: @neighbour_priority,
        conditions: [path_starts_with("/#{resource}")],
        on_receive: [step]
      }
    end
  end

  # The pipeline's step-time budget caps a step at what is left of it, and
  # the request and the response step share it: room for both at a code
  # step's timeout. Every profile pipeline has the same budget, so under
  # load no profile times out where another is only slow.
  @deadline_ms 2 * 60_000

  # A step may take 60 s: a 50-100 MB payload mapped whole takes 1-3 s
  # alone (5 MB in 120 ms, measured), but with 32 of them at once under
  # load, past 20 s; a profile run measures the step, not its timeout. Every
  # profile step that names no timeout gets it, so a Transform, Set or
  # Validate step has the room a Script step has.
  @step_timeout_ms 60_000

  # Every field a definition may set, at the value a fresh pipeline has, so
  # updating a pipeline an earlier run left behind gives exactly what
  # creating it would: nothing of an older definition survives.
  @fresh %{
    description: nil,
    conditions: [],
    on_receive: [],
    on_send: [],
    on_error: [],
    deadline_ms: @deadline_ms,
    body_max_bytes: nil,
    over_limit: "refuse",
    request_body_index: "auto",
    response_body_index: "auto",
    labels: %{}
  }

  # The pipeline of that name from an earlier run, updated to this
  # definition and enabled, keeping its id; created when there is none.
  defp put_pipeline(tenant_id, name, sections, opts) do
    attrs =
      @fresh
      |> Map.merge(%{
        name: "#{@name_prefix} #{name}",
        enabled: true,
        # The default: the neighbours (priority 50) are tried before it.
        priority: @profile_priority
      })
      |> Map.merge(sections)
      |> step_timeouts_in_sections()

    case Map.get(Keyword.get(opts, :existing, %{}), attrs.name) do
      nil -> create_pipeline(tenant_id, Map.put(attrs, :tenant_id, tenant_id))
      pipeline -> update_pipeline(tenant_id, pipeline, attrs)
    end
  end

  # `@step_timeout_ms` on every plugin step that names no timeout, in the
  # legacy lists and the sections alike, and inside a container's steps
  # (a choice's branches and otherwise, a try's steps and catches); a
  # container itself takes no timeout.
  @step_lists [:on_receive, :on_send, :before, :implementation, :after, :on_error]

  defp step_timeouts_in_sections(attrs),
    do:
      Enum.reduce(
        @step_lists,
        attrs,
        &Map.replace_lazy(&2, &1, fn steps -> step_timeouts(steps) end)
      )

  defp step_timeouts(steps), do: Enum.map(steps, &step_timeout/1)

  defp step_timeout(%{"plugin" => _plugin} = step) when not is_map_key(step, "type"),
    do: Map.put_new(step, "timeout_ms", @step_timeout_ms)

  defp step_timeout(%{} = node) do
    node
    |> Map.replace_lazy("steps", &step_timeouts/1)
    |> Map.replace_lazy("otherwise", &step_timeouts/1)
    |> Map.replace_lazy("branches", &Enum.map(&1, fn branch -> step_timeout(branch) end))
    |> Map.replace_lazy("catches", &Enum.map(&1, fn caught -> step_timeout(caught) end))
  end

  # The profiles are written as a request list and a response list around
  # the upstream (`on_receive`, `on_send`): Before and After around an
  # Upstream (`Flow.from_legacy/3`), since load tests run against a real
  # upstream.
  defp flow_attrs(attrs) do
    if Flow.legacy?(attrs) do
      sections = Flow.from_legacy(attrs, true)

      attrs
      |> Map.drop([:on_receive, :on_send, :continue])
      |> Map.merge(%{
        before: sections["before"],
        implementation: sections["implementation"],
        after: sections["after"],
        on_error: sections["on_error"]
      })
    else
      # A definition written in sections leaves the fresh legacy lists out.
      Map.drop(attrs, [:on_receive, :on_send, :continue])
    end
  end

  defp update_pipeline(tenant_id, pipeline, attrs) do
    attrs = flow_attrs(attrs)

    case Ash.update(pipeline, attrs, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, pipeline.id}

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot update pipeline #{attrs.name}: #{inspect(error)}")
        {:error, {:update_pipeline, attrs.name, error}}
    end
  end

  defp create_pipeline(tenant_id, attrs) do
    attrs = flow_attrs(attrs)

    case Ash.create(Pipeline, attrs, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, pipeline} ->
        {:ok, pipeline.id}

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot create pipeline #{attrs.name}: #{inspect(error)}")
        {:error, {:create_pipeline, attrs.name, error}}
    end
  end

  defp create_secret(tenant_id) do
    attrs = %{
      key: @secret_key,
      value: "loadtest-secret-#{System.unique_integer([:positive])}",
      is_secret: true,
      is_global: true,
      tenant_id: tenant_id
    }

    case Ash.create(Variable, attrs, actor: SystemActor.new(), tenant: tenant_id) do
      {:ok, _variable} ->
        :ok

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot create #{@secret_key}: #{inspect(error)}")
        {:error, {:create_variable, error}}
    end
  end

  defp create_caller(tenant_id) do
    attrs = %{
      tenant_id: tenant_id,
      display_name: @caller_name,
      auth_methods: [:password],
      auth_match: :any,
      active: true,
      pipelines_may_act_as: true
    }

    case Ash.create(ProxyUser, attrs, authorize?: false, tenant: tenant_id) do
      {:ok, caller} ->
        {:ok, caller}

      {:error, error} ->
        Logger.error("PipelineProfiles: cannot create the caller: #{inspect(error)}")
        {:error, {:create_caller, error}}
    end
  end

  ## The profiles: `{name, sections}` per pipeline

  defp definitions("headers", _caller, _opts) do
    [
      {"headers",
       %{
         on_receive: [
           rewrite([
             %{
               "type" => "headers",
               "set" => %{"X-Loadtest-One" => "1", "X-Loadtest-Two" => "2"}
             }
           ])
         ],
         on_send: [set_header("X-Loadtest-Resp", "ok")]
       }}
    ]
  end

  defp definitions("transform:stream", _caller, _opts) do
    wrap = fn mark ->
      transform([
        %{"action" => "prepend", "value" => ~s([{"lt":"#{mark}"},)},
        %{"action" => "append", "value" => "]"}
      ])
    end

    [{"transform stream", %{on_receive: [wrap.("req")], on_send: [wrap.("res")]}}]
  end

  # The same body as `transform:stream`, by actions that hold it: the
  # anchored patterns match once, at the start and at the end.
  defp definitions("transform:full", _caller, _opts) do
    wrap = fn mark ->
      transform([
        %{
          "action" => "regex_replace",
          "pattern" => "\\A\\[",
          "replacement" => ~s([{"lt":"#{mark}"},[)
        },
        %{"action" => "regex_replace", "pattern" => "\\]\\z", "replacement" => "]]"}
      ])
    end

    [
      {"transform full",
       %{body_max_bytes: 0, on_receive: [wrap.("req")], on_send: [wrap.("res")]}}
    ]
  end

  defp definitions("script:stream", _caller, _opts) do
    each = fn mark -> script(String.replace(@each_source, "MARK", mark), %{}) end

    [
      {"script stream",
       %{
         on_receive: [each.("req")],
         on_send: [each.("res")]
       }}
    ]
  end

  defp definitions("script:full", _caller, _opts) do
    full = fn mark, body ->
      @full_source
      |> String.replace("MARK", mark)
      |> String.replace("BODY", body)
      |> script(%{})
    end

    [
      {"script full",
       %{
         body_max_bytes: 0,
         on_receive: [full.("req", "req.body")],
         on_send: [full.("res", "res.body")]
       }}
    ]
  end

  defp definitions("script_json:" <> way, _caller, _opts) when way in ["decode", "json"] do
    edit = fn mark, side ->
      source =
        if way == "decode",
          do: """
          if not #{side}.body or #{side}.body == "" then return nil end
          local records = json.decode(#{side}.body)
          if records[1] then records[1].lt = "#{mark}" end
          return json.encode(records)
          """,
          else: """
          local records = #{side}.json
          if not records then return nil end
          if records[1] then records[1].lt = "#{mark}" end
          return records
          """

      script(source, %{})
    end

    [
      {"script_json #{way}",
       %{body_max_bytes: 0, on_receive: [edit.("req", "req")], on_send: [edit.("res", "res")]}}
    ]
  end

  defp definitions("javascript:full", _caller, _opts) do
    full = fn mark, side ->
      %{
        "plugin" => "javascript",
        "timeout_ms" => @step_timeout_ms,
        "settings" => %{
          "source" =>
            @javascript_full_source
            |> String.replace("MARK", mark)
            |> String.replace("BODY", side),
          "memory_limit" => %{"mode" => "body"}
        }
      }
    end

    [
      {"javascript full",
       %{
         body_max_bytes: 0,
         on_receive: [full.("req", "req.body")],
         on_send: [full.("res", "res.body")]
       }}
    ]
  end

  defp definitions("lua54:full", _caller, _opts) do
    full = fn mark, side ->
      %{
        "plugin" => "lua54",
        "timeout_ms" => @step_timeout_ms,
        "settings" => %{
          "source" =>
            @lua54_full_source
            |> String.replace("MARK", mark)
            |> String.replace("BODY", side),
          "memory_limit" => %{"mode" => "body"}
        }
      }
    end

    [
      {"lua54 full",
       %{
         body_max_bytes: 0,
         on_receive: [full.("req", "req.body")],
         on_send: [full.("res", "res.body")]
       }}
    ]
  end

  # One step per side that returns 1 into a variable, on the head: what
  # the call costs without a body. Script works out from its Lua that it
  # reads none; a guest step is told (`reads_body: false`).
  defp definitions("script:trivial", _caller, _opts),
    do: trivial("script trivial", fn side -> script("return 1", %{"target" => var(side)}) end)

  defp definitions(profile, _caller, _opts)
       when profile in ["javascript:trivial", "lua54:trivial"] do
    [plugin, _kind] = String.split(profile, ":")

    trivial("#{plugin} trivial", fn side ->
      %{
        "plugin" => plugin,
        "timeout_ms" => @step_timeout_ms,
        "settings" => %{"source" => "return 1", "target" => var(side), "reads_body" => false}
      }
    end)
  end

  defp definitions("branching", _caller, _opts) do
    [
      {"branching",
       %{
         on_receive: [
           choice(
             [
               {[header_is("x-loadtest-branch", "a")], [set_header("X-Loadtest-Branch", "a")]},
               {[header_is("x-loadtest-branch", "b")], [set_header("X-Loadtest-Branch", "b")]},
               {[header_is("x-loadtest-branch", "c")], [set_header("X-Loadtest-Branch", "c")]}
             ],
             [set_header("X-Loadtest-Branch", "other")]
           ),
           %{
             "type" => "try",
             "steps" => [
               choice([
                 {[header_is("x-loadtest-fail", "1")],
                  [
                    %{
                      "plugin" => "fail",
                      "settings" => %{"type" => "loadtest", "message" => "load test failure"}
                    }
                  ]}
               ])
             ],
             "catches" => [
               %{
                 "errors" => ["*"],
                 "steps" => [set_header("X-Loadtest-Caught", "1")],
                 "then" => "continue"
               }
             ]
           }
         ]
       }}
    ]
  end

  defp definitions("request_step", caller, opts) do
    url = Keyword.get(opts, :service_url, @default_service_url)

    # The call goes out through the forward side; its path is no route of
    # the profile, so it matches none of these pipelines. The Implementation
    # has no Upstream step: the Respond step answers with the call's status,
    # so the run measures the Request step and nothing else.
    call = %{
      "plugin" => "request",
      "settings" => %{
        "method" => "GET",
        "url" => url,
        "proxy_user_id" => caller.id,
        "timeout_ms" => 10_000,
        "targets" => [
          %{"output" => "status", "to" => %{"in" => "vars", "name" => "svc_status"}}
        ]
      }
    }

    [{"request_step", sections([call, respond("${var.svc_status}", "svc ${var.svc_status}")])}]
  end

  defp definitions("secrets", _caller, _opts) do
    ref = "{{secret.#{@secret_key}}}"

    [
      {"secrets",
       %{
         on_receive: [
           rewrite([
             %{"type" => "headers", "set" => %{"X-Loadtest-Key" => ref}},
             %{"type" => "query", "add" => %{"lkey" => ref}}
           ])
         ]
       }}
    ]
  end

  # The same array as `transform:stream`, with the secret in the element
  # the steps put first: streamed on both sides.
  defp definitions("secrets:body", _caller, _opts) do
    ref = "{{secret.#{@secret_key}}}"

    wrap =
      transform([
        %{"action" => "prepend", "value" => ~s([{"lk":"#{ref}"},)},
        %{"action" => "append", "value" => "]"}
      ])

    [{"secrets body", %{on_receive: [wrap], on_send: [wrap]}}]
  end

  # L-7: the held body (no limit, so spooled past the threshold) is the
  # Request step's source; the mock hashes what it gets. The call itself
  # goes out through the forward side, so its path is kept out.
  defp definitions("large_body:request", caller, opts) do
    url =
      opts
      |> Keyword.get(:service_url, @default_service_url)
      |> URI.parse()
      |> Map.put(:path, "/upload/service")
      |> Map.put(:query, nil)
      |> URI.to_string()

    [
      {"large_body request",
       %{
         body_max_bytes: 0,
         conditions: [
           %{
             "type" => "path",
             "operator" => "starts_with",
             "pattern" => "/upload/service",
             "negate" => true
           }
         ],
         on_receive: [
           %{
             "plugin" => "request",
             "settings" => %{
               "method" => "POST",
               "url" => url,
               "proxy_user_id" => caller.id,
               "timeout_ms" => 60_000,
               "source" => %{"in" => "request_body"},
               "targets" => [
                 %{"output" => "status", "to" => %{"in" => "vars", "name" => "svc_status"}}
               ]
             }
           },
           set_header("X-Loadtest-Svc", "${var.svc_status}")
         ]
       }}
    ]
  end

  defp definitions("upstream", _caller, _opts) do
    [{"upstream", sections([%{"id" => "upstream", "type" => "upstream"}])}]
  end

  defp definitions("response_cache", _caller, _opts) do
    cache = %{
      "type" => "around",
      "plugin" => "response_cache",
      "id" => "response-cache",
      "settings" => %{"ttl" => 300},
      "steps" => [%{"id" => "upstream", "type" => "upstream"}]
    }

    [{"response_cache", sections([cache])}]
  end

  defp definitions("json_index:" <> index, _caller, _opts)
       when index in ["auto", "off", "always"],
       do: [{"json_index #{index}", json_index_definition(index, fn _kind -> [] end)}]

  defp definitions("json_write:" <> index, _caller, _opts) when index in ["auto", "off"] do
    # One Set step writing two fields before the four reads.
    write = fn kind ->
      [
        %{
          "plugin" => "set",
          "settings" => %{
            "values" =>
              for path <- @json_write_fields do
                %{"to" => %{"in" => kind, "path" => path}, "value" => "MARK"}
              end
          }
        }
      ]
    end

    [{"json_write #{index}", json_index_definition(index, write)}]
  end

  defp definitions("validate:" <> kind, _caller, _opts) when kind in ["split", "whole"] do
    records = %{
      "items" => %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "integer"}}
      }
    }

    schema = if kind == "whole", do: Map.put(records, "not", %{"type" => "null"}), else: records

    # The side is the step's phase: settings name none.
    validate = %{
      "plugin" => "validate",
      "settings" => %{"schema" => schema, "on_invalid" => "continue"}
    }

    [{"validate #{kind}", %{body_max_bytes: 0, on_receive: [validate], on_send: [validate]}}]
  end

  defp json_index_definition(index, before_reads) do
    reads = fn kind ->
      for n <- @json_index_records do
        %{
          "plugin" => "set",
          "settings" => %{
            "values" => [
              %{
                "to" => %{"in" => "vars", "name" => "json_#{n}"},
                "from" => %{"in" => kind, "path" => "#{n}.id"},
                "default" => ""
              }
            ]
          }
        }
      end
    end

    %{
      body_max_bytes: 0,
      request_body_index: index,
      response_body_index: index,
      on_receive: before_reads.("request_body") ++ reads.("request_body"),
      on_send: before_reads.("response_body") ++ reads.("response_body")
    }
  end

  # `wasm:full`: the example module, stored for the tenant (an install
  # that finds it stored takes it as it is), by its digest.
  @wasm_module_name "json_transform.wasm"

  defp wasm_full(digest) do
    step = fn mark ->
      %{
        "plugin" => "wasm_module",
        "timeout_ms" => @step_timeout_ms,
        "settings" => %{
          "module" => %{"digest" => "sha256:" <> digest, "name" => @wasm_module_name},
          "source" => ~s({"set": {"lt": "#{mark}"}}),
          # The language's Body × factor (8): the module peaks near six
          # times the body (24 of 32 MiB on a 4 MiB one).
          "memory_limit" => %{"mode" => "body"}
        }
      }
    end

    [
      {"wasm full",
       %{
         body_max_bytes: 0,
         on_receive: [step.("req")],
         on_send: [step.("res")]
       }}
    ]
  end

  defp store_wasm_module(tenant_id) do
    path =
      Application.app_dir(:alternera_plugin_wasm_module, "priv/examples/#{@wasm_module_name}")

    with {:ok, module} <- wasm_plugin(),
         {:ok, bytes} <- read_module(path),
         {:ok, user_id} <- tenant_admin(tenant_id),
         {:ok, %{digest: digest}} <- store_module(module, tenant_id, user_id, bytes) do
      {:ok, digest}
    end
  end

  defp wasm_plugin do
    case PluginRegistry.fetch("wasm_module") do
      {:ok, module} ->
        {:ok, module}

      :error ->
        Logger.error(
          "PipelineProfiles: wasm:full needs the WebAssembly module plugin, which is not installed (:experimental_plugins is off)"
        )

        {:error, :wasm_module_not_installed}
    end
  end

  defp read_module(path) do
    case File.read(path) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, reason} ->
        Logger.error("PipelineProfiles: cannot read #{path}: #{inspect(reason)}")
        {:error, {:wasm_module_file, reason}}
    end
  end

  # A stored module is the uploading user's, who must be allowed to edit
  # the tenant's pipelines: an admin of the tenant whose membership and
  # account are both enabled, as the harness's own API key is; the first
  # by membership id, so every install picks the same one.
  defp tenant_admin(tenant_id) do
    UserTenantMembership
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and role == :tenant_admin and disabled == false and
        user.disabled == false
    )
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.limit(1)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [membership]} ->
        {:ok, membership.user_id}

      {:ok, []} ->
        Logger.error(
          "PipelineProfiles: wasm:full stores its module as a tenant admin, and tenant #{tenant_id} has none"
        )

        {:error, :no_tenant_admin}

      {:error, error} ->
        Logger.error(
          "PipelineProfiles: could not read tenant #{tenant_id}'s admins: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp store_module(module, tenant_id, user_id, bytes) do
    case module.accept_file(tenant_id, user_id, @wasm_module_name, bytes) do
      {:ok, accepted} ->
        {:ok, accepted}

      {:error, message} ->
        Logger.error("PipelineProfiles: the WebAssembly module was refused: #{message}")
        {:error, {:wasm_module_refused, message}}
    end
  end

  # A definition written in sections (a cache node has no legacy form).
  defp sections(implementation),
    do: %{before: [], implementation: implementation, after: [], on_error: []}

  ## Step builders (the shapes of `system_test/support/pipeline_scenario_helper.ex`)

  defp rewrite(rewrites),
    do: %{"plugin" => "rewrite", "settings" => %{"rewrites" => rewrites}}

  defp set_header(name, value), do: rewrite([%{"type" => "headers", "set" => %{name => value}}])

  defp respond(status, body),
    do: %{
      "plugin" => "respond",
      "settings" => %{"status" => status, "body" => body, "content_type" => "text/plain"}
    }

  defp transform(actions), do: %{"plugin" => "transform", "settings" => %{"actions" => actions}}

  defp script(source, extra),
    do: %{
      "plugin" => "script",
      "timeout_ms" => @step_timeout_ms,
      "settings" => Map.merge(%{"language" => "lua", "source" => source}, extra)
    }

  defp trivial(name, step),
    do: [{name, %{on_receive: [step.("req")], on_send: [step.("res")]}}]

  defp var(side), do: %{"in" => "vars", "name" => "loadtest_#{side}"}

  defp path_starts_with(route),
    do: %{"type" => "path", "operator" => "starts_with", "pattern" => route}

  defp header_is(name, value),
    do: %{"type" => "header", "name" => name, "operator" => "equals", "value" => value}

  defp choice(branches, otherwise \\ []),
    do: %{
      "type" => "choice",
      "branches" =>
        Enum.map(branches, fn {conditions, steps} -> %{"when" => conditions, "steps" => steps} end),
      "otherwise" => otherwise
    }
end
