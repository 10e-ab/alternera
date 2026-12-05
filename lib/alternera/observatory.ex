defmodule Alternera.Observatory do
  @moduledoc """
  Ash domain for the Test Observatory - continuous test monitoring and benchmarking.

  Also exposes the runner-bundle helpers (027): where the system/load test
  suites live (`runner_root/0`), whether a runnable bundle is present
  (`runner_available?/0`), and the bundle's build metadata
  (`runner_manifest/0`). In a dev checkout the source tree itself is the
  runner; in a release the Dockerfile bakes a pre-built bundle (default
  `/app/runner`) whose `RUNNER_MANIFEST` file marks it usable.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Conformance, Download, Telemetry}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.Observatory.TestRun
    resource Alternera.Observatory.TestResult
    resource Alternera.Observatory.PerformanceMetric
    resource Alternera.Observatory.Target
    resource Alternera.Observatory.Schedule
  end

  alias Alternera.Observatory.TestRun

  @manifest_file "RUNNER_MANIFEST"

  # Prefix for the per-instance run-execution queues. Kept distinct from the
  # "observatory_scheduler" queue so prefix matching (cleanup sweeps, Oban Web
  # filtering) cannot confuse the two.
  @instance_queue_prefix "observatory_instance_"

  # Single source of truth for the load-test protocol list (027) — consumed
  # by TestWorker, the Observatory LiveView, and the MCP tools, which had
  # drifted apart when each kept its own copy.
  @default_load_test_protocols ~w(http https http2 http2c http1_http2 http2_http1 https1_https2 https2_https1 websocket websocket_tls http_passthrough https_passthrough)

  # Secure forward-proxy ingress variants (029): the same traffic as `http`,
  # reached over TLS / TLS + client certificate on the proxy port. They are
  # selectable but NOT part of the default sweep, because they only run
  # against a target whose proxy port actually terminates TLS — including
  # them by default would fail every run on a target without secure ingress
  # configured. Pick them explicitly (`protocols:` arg, OBSERVATORY_PROTOCOLS,
  # or the LiveView's protocol picker) when comparing ingress cost.
  @secure_ingress_protocols ~w(tls_proxy_http mtls_proxy_http mtls_proxy_https_passthrough mtls_proxy_https mtls_proxy_https2)

  @doc """
  All selectable load-test protocols, in display order.

  This is the *validation* list: `TestWorker` filters any explicitly
  requested protocol against it, so a protocol missing here cannot be run
  even when named directly.
  """
  def protocols, do: @default_load_test_protocols ++ @secure_ingress_protocols

  @doc """
  Protocols a run uses when it does not name any — i.e. the default sweep.

  Deliberately narrower than `protocols/0`: see `@secure_ingress_protocols`.
  """
  def default_protocols, do: @default_load_test_protocols

  # Single source of truth for the load-test payload sizes — what the
  # Observatory UI labels "Size" and the run config carries as `payloads`.
  # `TestWorker` and the Observatory LiveView each kept their own copy; the
  # search fields would have made a third.
  @payload_sizes ~w(small medium large)

  @doc """
  Load-test payload sizes, in display order.

  The vocabulary behind the Observatory's "Size" filter, the `payloads` run
  config key and the `x-load-test-size` request header the runner stamps on
  every request.
  """
  def payload_sizes, do: @payload_sizes

  # The request methods `load_test/load_test.exs` accepts for `-M`. A run
  # mixes every selected method into one run, so methods are a run-wide
  # option like `multiplier`, not a protocol x payload sub-run dimension.
  @http_methods ~w(get post put patch delete)

  @doc """
  Load-test HTTP methods, in display order.

  The vocabulary behind the `methods` run config key, which `TestWorker`
  hands to `run_load_test.sh -M`. The default is `["get"]`. WebSocket
  protocols ignore it.
  """
  def http_methods, do: @http_methods

  # Pipeline axes of a load run (spec 047): the doors the traffic enters by,
  # the pipeline profiles installed on the Load Test tenant, and the
  # evaluation modes (`Testing.PipelineProfiles`, `run_load_test.sh
  # --door/--pipeline-profile/--mode`).
  @load_doors ~w(forward reverse)
  @pipeline_modes ~w(interpreted compiled)
  @pipeline_profiles ~w(none headers transform:stream transform:full script:stream script:full
                        script:trivial javascript:trivial javascript:full lua54:trivial
                        lua54:full wasm:full javascript:trivial@wasmex javascript:full@wasmex
                        lua54:trivial@wasmex lua54:full@wasmex wasm:full@wasmex
                        branching request_step secrets secrets:body
                        large_body:request upstream response_cache
                        json_index:auto json_index:off json_index:always json_write:auto
                        json_write:off validate:split validate:whole
                        script_json:decode script_json:json)

  # The protocols the reverse door takes (`load_test.exs` exits 2 on others).
  @reverse_door_protocols ~w(http https http2)

  @doc "The doors a load run can enter by."
  def load_doors, do: @load_doors

  @doc "The pipeline evaluation modes a load run can use."
  def pipeline_modes, do: @pipeline_modes

  @doc "The pipeline profiles a load run can install (`Testing.PipelineProfiles.profiles/0`)."
  def pipeline_profiles, do: @pipeline_profiles

  @doc """
  A pipeline profile's name today. Before the port runtime became the
  WebAssembly language steps' default, a guest profile ran on wasmex as
  named and on the port runtime with `@port`; now it runs on the port
  runtime as named and on wasmex with `@wasmex`. A `<profile>@port` from
  then (a queued job, a trigger's arguments) is the plain name now, the
  same runtime; any other name is answered as it is. The run history was
  renamed the same way (the `wasm_port_default_profiles` migration).
  """
  @spec current_profile(term()) :: term()
  def current_profile(name) when is_binary(name) do
    case String.split(name, "@port") do
      [base, ""] -> if (base <> "@wasmex") in @pipeline_profiles, do: base, else: name
      _other -> name
    end
  end

  def current_profile(name), do: name

  @doc "The load protocols the reverse door takes."
  def reverse_door_protocols, do: @reverse_door_protocols

  # Each preset expands to run-config keys; a key the trigger gives itself
  # wins. A preset names no scenarios: its runs take the configured ones
  # (`TestWorker`'s `configured_scenarios/0`), as every other load run does,
  # so a pipeline run compares with a plain one scenario for scenario.
  # Sized to finish inside the stuck-run cutoff (about 55 minutes for a
  # whole parent run, research R8), from the Observatory's own passed load
  # runs at scenarios 1-5: about 25-55 s per small-payload child and about
  # 95 s per large one, before the pipeline's own cost.
  #
  # Every preset runs interpreted. A trigger that names its own `modes`
  # (`["interpreted", "compiled"]`, or `["compiled"]`) wins, as any key it
  # sets does, and the run doubles for every profile but `none`.
  #
  #   pipeline-smoke         3 profiles x 2 doors x 2 protocols = 12 runs, ~12 min
  #   pipeline-full-forward  9 profiles x 3 protocols = 27 runs, ~25 min
  #   pipeline-full-reverse  9 profiles x 3 protocols = 27 runs, ~25 min
  #   pipeline-large         5 profiles x 2 doors x 2 protocols = 20 large runs, ~35 min,
  #                          on the profiles' own (stress) tables, the audit's L cases
  #   pipeline-engines       4 profiles x 2 protocols x 2 payloads = 16 runs, ~20 min
  #   json-index             4 profiles x 2 protocols x 2 payloads = 16 runs, ~30 min
  #   json-write             3 profiles x 2 protocols x 2 payloads = 12 runs, ~8 min
  #   json-validate          3 profiles x 2 protocols x 2 payloads = 12 runs, ~8 min
  #   json-script            3 profiles x 2 protocols x 2 payloads = 12 runs, ~10 min
  #   wasm-runtimes          12 profiles x 2 payloads = 24 runs, ~30 min
  @presets %{
    "pipeline-smoke" => %{
      "pipeline_profiles" => ~w(none headers transform:full),
      "doors" => ~w(forward reverse),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(small),
      "methods" => ~w(get post)
    },
    "pipeline-full-forward" => %{
      "pipeline_profiles" =>
        ~w(none headers transform:stream transform:full script:stream script:full branching
           request_step secrets),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http https http2),
      "payloads" => ~w(small),
      "methods" => ~w(get post)
    },
    "pipeline-full-reverse" => %{
      "pipeline_profiles" =>
        ~w(none headers transform:stream transform:full script:stream script:full branching
           request_step secrets),
      "doors" => ~w(reverse),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http https http2),
      "payloads" => ~w(small),
      "methods" => ~w(get post)
    },
    "pipeline-large" => %{
      "pipeline_profiles" => ~w(none transform:stream transform:full script:stream script:full),
      # Each body profile's own table (L-1, L-2), up to 100 MB streamed;
      # every other preset compares profiles on the shared table.
      "large_table" => "stress",
      "doors" => ~w(forward reverse),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(large),
      "methods" => ~w(get post)
    },
    # The same whole-body rewrite by each step that runs code: Script,
    # JavaScript and a compiled WebAssembly module, against no pipeline.
    "pipeline-engines" => %{
      "pipeline_profiles" => ~w(none script:full javascript:full wasm:full),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(small large),
      "methods" => ~w(get post)
    },
    # The body's JSON index (`Plugin.JsonDoc`): four steps reading paths
    # from each body, the index built at the first read, never, or before
    # the first step, against no pipelines; `medium` puts the `/medium`
    # bodies just over the index's 64 KiB threshold, `large` spools.
    "json-index" => %{
      "pipeline_profiles" => ~w(none json_index:auto json_index:off json_index:always),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(medium large),
      "methods" => ~w(get post)
    },
    # Writes into the body through the document (`Plugin.JsonDoc` edits): a
    # Set step writing two fields before the four reads, against the reads
    # alone.
    "json-write" => %{
      "pipeline_profiles" => ~w(json_index:auto json_write:auto json_write:off),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(medium large),
      "methods" => ~w(get post)
    },
    # Validate JSON on held bodies: a schema checked one record at a time
    # through the body's document, against the same schema decoded whole,
    # against no pipelines.
    # The language steps on each WebAssembly runtime: the port runtime's OS
    # processes, the default, against wasmex in the node (`@wasmex`), on a
    # step that costs only its call (`trivial`, on the head) and on a
    # whole-body rewrite (`full`), with Script's interpreter beside them.
    "wasm-runtimes" => %{
      "pipeline_profiles" =>
        ~w(none script:trivial javascript:trivial javascript:trivial@wasmex lua54:trivial
           lua54:trivial@wasmex javascript:full javascript:full@wasmex lua54:full
           lua54:full@wasmex wasm:full wasm:full@wasmex),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http),
      "payloads" => ~w(small large),
      "methods" => ~w(get post)
    },
    "json-validate" => %{
      "pipeline_profiles" => ~w(none validate:split validate:whole),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(medium large),
      "methods" => ~w(get post)
    },
    # A Script editing one record of each body: by `json.decode` and
    # `json.encode` of the whole body, against `res.json` written back as
    # edits of the body's document, against no pipelines.
    "json-script" => %{
      "pipeline_profiles" => ~w(none script_json:decode script_json:json),
      "doors" => ~w(forward),
      "modes" => ~w(interpreted),
      "protocols" => ~w(http http2),
      "payloads" => ~w(medium large),
      "methods" => ~w(get post)
    }
  }

  @doc """
  The load presets (spec 047): name → the run-config keys it stands for.
  A trigger that names a `preset` gets these keys unless it gives one
  itself (`expand_preset/1`).
  """
  def presets, do: @presets

  @doc """
  A run config with its `preset` expanded: the preset's keys under the
  config's own (a key the config sets wins). An unknown preset is left
  alone; `TestWorker` refuses it.
  """
  def expand_preset(%{"preset" => preset} = config) when is_map_key(@presets, preset),
    do: Map.merge(Map.fetch!(@presets, preset), config)

  def expand_preset(config), do: config

  @run_config_keys ~w(protocols payloads methods warmup scenarios multiplier test_files suite suites sections cases exclude_cases protocol
                      doors pipeline_profiles modes large_table preset replicates ceilings)

  @doc """
  Every run-configuration key a trigger may carry and `TestWorker` reads:
  the load-test knobs (`protocols`, `payloads`, `methods`, `warmup`,
  `scenarios`, `multiplier`, `replicates`, `ceilings`), the pipeline axes
  (`doors`, `pipeline_profiles`, `modes`, or a `preset` naming them),
  `large_table` (`"stress"` runs a large pipeline run on each body
  profile's own table rather than the shared one), the
  system-test file subset (`test_files`) and the
  conformance selection (`suite`/`suites`, `sections`, `cases`,
  `exclude_cases`) and the download run's leg (`protocol`).

  ⚠️ `protocol` (singular) is the DOWNLOAD run's leg; `protocols` (plural)
  is the load run's protocol list. They are different keys, and dropping
  the singular one would silently run the first leg every time.

  This is THE list every hop of a run chain forwards — `ScheduleWorker` →
  `PullWorker` → (`RestartWorker` →) `TestWorker`. Each worker used to keep
  its own copy, and the copies drifted: `RestartWorker` forwarded only the
  load keys, so a scheduled conformance or file-subset run that took the
  self-update path came back from the restart with its selection gone and
  ran the default suite / every file instead. Add a new key here, never in
  a worker.
  """
  def run_config_keys, do: @run_config_keys

  @doc """
  This instance's private Oban queue for Observatory run execution.

  Run-execution jobs (`PullWorker`, `TestWorker`, `RestartWorker`) are pinned
  to the instance that initiated the run by enqueuing onto this queue, which
  only this instance polls (started at boot with `local_only: true`). Without
  pinning, any instance sharing the database — another node of a
  multi-instance deployment, or a stray second dev server — can grab the job,
  and then every PubSub broadcast (run rows appearing live) and the
  `LiveOutput` stream (node-local ETS) happen on the wrong node: the tab that
  started the run never updates.

  The name is only as unique as `InstanceIdentity.id/0` — set `INSTANCE_ID`
  (or distinct node names) when running several instances against one
  database, and keep it stable across restarts: the self-update flow enqueues
  `RestartWorker` before restarting and relies on the rebooted instance
  polling the same queue. Jobs pinned to an instance that never returns are
  cancelled by `StuckRunCleanupWorker`.

  `ScheduleWorker`'s own dispatch ticks must NOT be pinned: their uniqueness
  (`keys: [:schedule_id]`) is what prevents two instances from dispatching
  the same schedule, and unique fields include the queue by default.
  """
  def instance_queue do
    @instance_queue_prefix <> Alternera.InstanceIdentity.id()
  end

  @doc """
  Concurrency for the per-instance run queue.

  ⚠️ Must be greater than 1, and the reason is not throughput. The queue
  carries two very different jobs: `TestWorker`, which occupies it for the
  whole length of a run (minutes to an hour), and `PullWorker`, which is
  short and — crucially — is what CREATES the run row. At a limit of 1 a
  trigger pressed while a run executes left its `PullWorker` sitting
  `available` behind it, so no row existed and the operator's click showed
  nothing at all: no queued run, no feedback, seemingly nothing happened.

  Runs are still executed one at a time; that is enforced by
  `TestWorker.queue_gate/1`, which keeps a waiting run `:pending` and snoozes
  its job. The queue's job is only to let a row be created promptly.
  """
  @spec instance_queue_limit() :: pos_integer()
  def instance_queue_limit, do: 5

  @doc """
  Prefix shared by every instance queue, as a SQL LIKE pattern
  (`observatory_instance_%` with the literal underscores escaped).

  Deliberately distinct from the `observatory_scheduler` queue name so a
  prefix match cannot sweep up schedule ticks.
  """
  def instance_queue_like_pattern do
    String.replace(@instance_queue_prefix, "_", "\\_") <> "%"
  end

  @doc """
  Root directory the runner scripts are spawned from.

  Configured via `:observatory_runner_root` (set in `config/runtime.exs` for
  releases, or `OBSERVATORY_RUNNER_ROOT`); falls back to the current working
  directory, which is correct for a dev checkout.
  """
  defdelegate runner_root(), to: Alternera.Conformance

  @doc """
  Why a download run must not start right now, or `nil` when it may.

  Two runs are in the way, for different reasons:

    * another download run — the suite owns ~600 MB of scratch per protocol
      and one tenant's protocol settings;
    * a live LOAD run — it drives the same tenant, and this run's credential
      mint ROTATES that tenant's minted identities, pulling the credential out
      from under a load run mid-flight.

  There is deliberately no reciprocal guard on the load side: changing when a
  load run may start would change load-run behaviour. The residual race — a
  load run starting mid-download — costs one re-runnable download run.
  """
  @spec download_refusal() :: String.t() | nil
  def download_refusal do
    cond do
      TestRun.has_active_run?(:download) ->
        "A download run is already running"

      TestRun.has_active_run?(:load) ->
        "A load test is running: a download run resets the same tenant's settings " <>
          "and rotates its minted credential"

      true ->
        nil
    end
  end

  @doc """
  True when test runs can actually execute on this deployment.

  A bundled runner advertises itself with a `RUNNER_MANIFEST` file; a dev
  checkout counts as available when the `system_test/` tree is present.
  """
  def runner_available? do
    root = runner_root()

    File.regular?(Path.join(root, @manifest_file)) or
      File.dir?(Path.join(root, "system_test"))
  end

  @doc """
  Parsed `RUNNER_MANIFEST` metadata, or `nil` when no manifest exists (dev
  checkout or slim image). Keys: `"runner_version"`, `"git_sha"`,
  `"git_branch"`, `"built_at"`, `"mix_env"` — all strings.
  """
  def runner_manifest do
    path = Path.join(runner_root(), @manifest_file)

    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case String.split(line, "=", parts: 2) do
            [key, value] -> [{String.trim(key), String.trim(value)}]
            _ -> []
          end
        end)
        |> Map.new()

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        require Logger
        Logger.error("Observatory: failed to read runner manifest #{path}: #{inspect(reason)}")
        nil
    end
  end

  @doc """
  MIX_ENV the runner bundle was built with (`"dev"` unless a manifest says
  otherwise) — passed to the runner scripts instead of a hardcoded value.
  """
  def runner_mix_env do
    case runner_manifest() do
      %{"mix_env" => env} when env != "" -> env
      _ -> "dev"
    end
  end
end
