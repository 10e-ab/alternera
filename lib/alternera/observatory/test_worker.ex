defmodule Alternera.Observatory.TestWorker do
  @moduledoc """
  Oban worker that waits for target health, then runs system tests, load
  tests, or a protocol-conformance suite (`Alternera.Conformance`) from
  the runner bundle and stores results.

  The run's Target (027) supplies hosts, credentials, and tenants; the
  runner bundle (`Observatory.runner_root/0`) supplies the suites. Scheduling
  lives in `Observatory.Schedule` rows evaluated by `ScheduleWorker`.

  ## Environment Variables

  Load test options (runtime):

    * `OBSERVATORY_PROTOCOLS` - comma-separated protocols (default:
      `Observatory.default_protocols/0`; the 029 secure-ingress variants are
      selectable but never default — see that module)
    * `OBSERVATORY_PAYLOAD` - comma-separated payload sizes: small, medium, large (default: `"small"`)
    * `OBSERVATORY_SCENARIOS` - comma-separated scenario numbers (default: `"1,2,3,4"`)
    * `OBSERVATORY_WARMUP_ROUNDS` - warmup rounds before measuring (default: `"1"`)
    * `OBSERVATORY_METHODS` - comma-separated HTTP methods: get, post, put, patch, delete (default: `"get"`)
    * `LOAD_TEST_MULTIPLIER` - request count multiplier (default: none)
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Ash.Query
  require Logger

  alias Alternera.Conformance
  alias Alternera.Download
  alias Alternera.Observatory
  alias Alternera.Observatory.LiveOutput
  alias Alternera.Observatory.LoadMultiplier
  alias Alternera.Observatory.LocalTargetSeeder
  alias Alternera.Observatory.MetricsParser
  alias Alternera.Observatory.OutputParser
  alias Alternera.Observatory.PerformanceMetric
  alias Alternera.Observatory.ProcessTree
  alias Alternera.Observatory.RunAbort
  alias Alternera.Observatory.Target
  alias Alternera.Observatory.TestResult
  alias Alternera.Observatory.TestRun
  alias Alternera.Telemetry.PerformanceMetrics

  @health_poll_interval_ms 2_000
  # Local target: generous window — the dev restart chain reboots the app
  # right before this worker runs. Remote targets fail fast instead (FR-014).
  @health_timeout_local_ms 60_000
  @health_timeout_remote_ms 10_000
  @pubsub_topic "observatory:runs"

  # Scenarios numbered >= this are overload scenarios: their pass rate is
  # informational and never fails a run. Must stay in sync with
  # `@overload_scenario_threshold` in ObservatoryLive and `overload_threshold`
  # in load_test/load_test.exs.
  @overload_scenario_threshold 5

  @default_payloads ["small"]
  @valid_payloads Alternera.Observatory.payload_sizes()
  @default_methods ["get"]
  @valid_methods Alternera.Observatory.http_methods()
  @default_scenarios "1,2,3,4"
  @default_warmup_rounds "1"
  @default_multiplier nil

  # The one download-report schema this worker understands (037).
  @download_report_schema 1

  # Grace between SIGTERM and SIGKILL for a runner being stopped.
  @kill_grace_ms 5_000

  # Exit status for a run the operator aborted. 130 is the shell's convention
  # for "terminated by SIGINT", and it cannot collide with a runner's own
  # codes (the runners use 0-3).
  @aborted_exit_status 130

  # How long a queued run waits before checking again whether the instance is
  # free. Runs last minutes to an hour, so a short interval only adds wake-ups;
  # a long one adds dead air between a run finishing and the next starting.
  @queue_poll_seconds 15

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run_id = Map.fetch!(args, "run_id")

    case queue_gate(run_id) do
      :run -> execute(run_id, args)
      {:snooze, seconds} -> {:snooze, seconds}
      :abandoned -> :ok
    end
  end

  # Only one Observatory run executes at a time, whatever its type.
  #
  # Manual triggers are pinned to this instance's own queue while scheduled
  # runs ride the shared one, so Oban's per-queue concurrency of 1 does NOT
  # keep the two apart: a manual download run would start on top of a running
  # scheduled system-test sweep, and the two then fight over the same proxy,
  # the same test API and the same tenant settings. (Observed: a download run
  # timing out minting its credential because a system-test sweep had the API
  # busy.)
  #
  # A run that has to wait stays `:pending` and its job is snoozed — that is
  # the honest state, and the operator sees it in the run list as queued, and
  # can abort it from there.
  #
  # Passing the gate marks the run `:running` (`TestRun.claim/1`), before its
  # health check: two runs whose jobs wake together would otherwise both find
  # nothing running and both start.
  defp queue_gate(run_id) do
    case TestRun.claim(run_id) do
      :claimed ->
        :run

      :finished ->
        # Aborted (or otherwise finished) while it sat in the queue. Its job
        # may already have been cancelled, but a job that slipped through must
        # not resurrect a run the operator stopped.
        Logger.info("Observatory TestWorker: run #{run_id} is no longer pending, skipping")
        :abandoned

      :busy ->
        Logger.info(
          "Observatory TestWorker: another Observatory run is executing, " <>
            "run #{run_id} stays queued"
        )

        # Says out loud that this run is waiting its turn. Without it the
        # janitor cannot tell a queued run from one stranded on a dead
        # instance's queue — both are `:pending` with a job attached — and
        # would fail exactly the runs the queue is working through.
        log_ash_error(
          TestRun.mark_queued(run_id, %{}, actor: Alternera.SystemActor.new()),
          "mark run #{run_id} queued"
        )

        {:snooze, @queue_poll_seconds}

      {:error, error} ->
        # Ask again rather than start unclaimed. A run that can never be
        # claimed is failed by `StuckRunCleanupWorker`, which cancels its job.
        Logger.error("Observatory TestWorker: could not claim run #{run_id}: #{inspect(error)}")
        {:snooze, @queue_poll_seconds}
    end
  end

  defp execute(run_id, args) do
    case precheck(run_id, args) do
      {:ok, test_type, target} ->
        # An abort during the health check found no process to signal; starting
        # the suite now would set the cancelled row running again.
        if batch_aborted?(run_id, Alternera.SystemActor.new()) do
          Logger.info("Observatory TestWorker: run #{run_id} was aborted before it started")
          :ok
        else
          run_suite(test_type, run_id, args, target)
        end

      {:error, reason} ->
        handle_precheck_failure(run_id, args, reason)
    end
  end

  defp run_suite(:system, run_id, args, target), do: run_system_tests(run_id, args, target)
  defp run_suite(:load, run_id, args, target), do: run_load_tests(run_id, args, target)

  defp run_suite(:conformance, run_id, args, target),
    do: run_conformance_tests(run_id, args, target)

  defp run_suite(:download, run_id, args, target), do: run_download_tests(run_id, args, target)

  # The run is `:running` from here on, so a crash must close it: left open it
  # would hold every other run back until the 130-minute timeout. The HTTP
  # client's pool exits rather than raises, so exits are caught too.
  defp precheck(run_id, args) do
    with {:ok, test_type} <- parse_test_type(run_id, Map.get(args, "test_type", "system")),
         {:ok, target} <- resolve_run_target(run_id),
         :ok <- ensure_runner_available(),
         :ok <- wait_for_health(target, test_type) do
      {:ok, test_type, target}
    end
  catch
    kind, reason ->
      Logger.error(
        "Observatory TestWorker: pre-run check crashed for run #{run_id}: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      {:error, {:crashed, Exception.format_banner(kind, reason, __STACKTRACE__)}}
  end

  defp parse_test_type(_run_id, "system"), do: {:ok, :system}
  defp parse_test_type(_run_id, "load"), do: {:ok, :load}
  defp parse_test_type(_run_id, "conformance"), do: {:ok, :conformance}
  defp parse_test_type(_run_id, "download"), do: {:ok, :download}

  defp parse_test_type(run_id, other) do
    Logger.error("Observatory TestWorker: unknown test type #{inspect(other)} for run #{run_id}")
    {:error, {:unknown_test_type, other}}
  end

  # The target a run executes against travels ON the run (stamped by
  # PullWorker at creation). Legacy runs enqueued before 027 fall back to the
  # local target.
  defp resolve_run_target(run_id) do
    actor = Alternera.SystemActor.new()

    case Ash.get(TestRun, run_id, actor: actor, error?: false) do
      {:ok, %TestRun{target_id: target_id}} when is_binary(target_id) ->
        case Ash.get(Target, target_id, actor: actor, error?: false) do
          {:ok, %Target{} = target} ->
            {:ok, target}

          {:ok, nil} ->
            Logger.error("Observatory: run #{run_id} references missing target #{target_id}")
            {:error, {:target_not_found, target_id}}

          {:error, error} ->
            Logger.error(
              "Observatory: failed to load target for run #{run_id}: #{inspect(error)}"
            )

            {:error, error}
        end

      {:ok, %TestRun{}} ->
        case LocalTargetSeeder.seed() do
          {:ok, target} -> {:ok, target}
          {:error, reason} -> {:error, reason}
        end

      {:ok, nil} ->
        Logger.error("Observatory: run #{run_id} not found")
        {:error, {:run_not_found, run_id}}

      {:error, error} ->
        Logger.error("Observatory: failed to load run #{run_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp ensure_runner_available do
    if Observatory.runner_available?() do
      :ok
    else
      {:error, :runner_not_available}
    end
  end

  # Pre-run health triage (FR-014). Requires the key MATCHING the test type
  # up front — a system run on a load-only target must fail immediately with
  # the missing-key triage message, not burn the health-poll window and then
  # crash in build_runner_env. Polls the target's health endpoint —
  # generously for the local target (the dev restart chain may still be
  # booting), briefly for remote targets — then verifies the test-mode API is
  # mounted. Auth failures short-circuit immediately: retrying a 401 is
  # pointless.
  defp wait_for_health(%Target{} = target, test_type) do
    with {:ok, api_key} <- required_api_key(target, test_type),
         base_url = api_base_url(target),
         :ok <- poll_health(base_url, api_key, health_deadline(target)) do
      probe_test_mode(base_url, api_key)
    end
  end

  defp health_deadline(%Target{is_local: true}),
    do: System.monotonic_time(:millisecond) + @health_timeout_local_ms

  defp health_deadline(%Target{}),
    do: System.monotonic_time(:millisecond) + @health_timeout_remote_ms

  defp poll_health(base_url, api_key, deadline) do
    case probe_health(base_url, api_key) do
      :ok ->
        :ok

      {:error, :auth_failed} = error ->
        error

      {:error, _retryable} = error ->
        if System.monotonic_time(:millisecond) > deadline do
          error
        else
          Process.sleep(@health_poll_interval_ms)
          poll_health(base_url, api_key, deadline)
        end
    end
  end

  @doc """
  Single-shot health probe against `{base_url}/api/system/health`.

  Returns `:ok`, or `{:error, :auth_failed | {:unhealthy, status} | :unreachable}`.
  """
  def probe_health(base_url, api_key) do
    # redirect: false — a prod release force_ssl-redirects any non-localhost
    # host to https; following it (Req's default) turns a clear
    # misconfiguration into a misleading :unreachable on port 443.
    case Req.get("#{base_url}/api/system/health",
           headers: [{"authorization", "Bearer #{api_key}"}],
           receive_timeout: 5_000,
           connect_options: [timeout: 5_000],
           retry: false,
           redirect: false
         ) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} when status in [401, 403] -> {:error, :auth_failed}
      {:ok, %{status: status}} when status in [301, 302, 307, 308] -> {:error, :https_redirect}
      {:ok, %{status: status}} -> {:error, {:unhealthy, status}}
      {:error, _} -> {:error, :unreachable}
    end
  end

  @doc """
  Verifies the target's test-mode API (`/api/test/*`) is mounted and
  accessible — the suites configure tenants through it. The real
  TestController returns 403 for everything when `test_mode_enabled` is off.

  Returns `:ok`, or `{:error, :not_test_enabled | :auth_failed | :unreachable}`.
  """
  def probe_test_mode(base_url, api_key) do
    case Req.get("#{base_url}/api/test/metrics/report",
           headers: [{"authorization", "Bearer #{api_key}"}],
           receive_timeout: 5_000,
           connect_options: [timeout: 5_000],
           retry: false,
           redirect: false
         ) do
      {:ok, %{status: status}} when status in 200..299 -> :ok
      {:ok, %{status: 401}} -> {:error, :auth_failed}
      {:ok, %{status: status}} when status in [403, 404] -> {:error, :not_test_enabled}
      {:ok, %{status: status}} when status in [301, 302, 307, 308] -> {:error, :https_redirect}
      {:ok, %{status: status}} -> {:error, {:unhealthy, status}}
      {:error, _} -> {:error, :unreachable}
    end
  end

  defp handle_precheck_failure(run_id, args, reason) do
    message = health_failure_message(reason)
    actor = Alternera.SystemActor.new()
    Logger.error("Observatory TestWorker: #{message} for run #{run_id}")

    log_ash_error(
      complete_run(
        run_id,
        %{
          status: :error,
          finished_at: DateTime.utc_now(),
          raw_output: message,
          failure_summary: failure_summary(reason)
        },
        actor: actor
      ),
      "complete run #{run_id} (pre-run check failure)"
    )

    # A load run fails here before any sub-run exists, and the parent is
    # hidden — without this the whole run vanishes from the UI.
    record_invisible_load_failure(run_id, args, message, failure_summary(reason), actor)

    broadcast_run_completed(run_id)

    {:error, reason}
  end

  @doc """
  Human message for each pre-run triage outcome — deliberately distinct per
  outcome (FR-014) so run history says WHY a target was unusable.
  """
  def health_failure_message(:unreachable),
    do: "Target unreachable: could not connect to the target's dashboard API"

  def health_failure_message(:auth_failed),
    do: "Target authentication failed: the configured API key was rejected"

  def health_failure_message(:not_test_enabled),
    do:
      "Target is not test-enabled: /api/test/* refused (set TEST_MODE_ENABLED=true on the target instance)"

  def health_failure_message(:https_redirect),
    do:
      "Target redirected the health check to HTTPS (force_ssl): use scheme https, " <>
        "or a phoenix host the target's force_ssl exempts (releases exempt only \"localhost\")"

  def health_failure_message(:runner_not_available),
    do:
      "Observatory runner not available on this deployment (image built with OBSERVATORY_RUNNER=0?)"

  def health_failure_message({:unhealthy, status}),
    do: "Target health check returned HTTP #{status}"

  def health_failure_message(:conformance_requires_local_target),
    do:
      "Conformance suites run only against the local target: the proxy must dial the " <>
        "suite's in-process upstream back on 127.0.0.1"

  def health_failure_message(:conformance_runner_not_available),
    do: "Conformance runner (conformance/run_conformance.sh) not present in the runner bundle"

  def health_failure_message({:unknown_conformance_suite, suite}),
    do: "Unknown conformance suite #{inspect(suite)}"

  def health_failure_message({:conformance_suite_unavailable, reason}), do: reason

  def health_failure_message(:download_runner_not_available),
    do: "Download suite (download_test/run_download_test.sh) not present in the runner bundle"

  def health_failure_message({:download_unavailable, reason}), do: reason

  def health_failure_message({:unknown_download_protocol, protocol}),
    do: "Unknown download protocol #{inspect(protocol)}"

  def health_failure_message({:missing_api_key, detail}),
    do: "API key unavailable: #{inspect(detail)}"

  def health_failure_message({:decrypt_failed, target}),
    do: "Could not decrypt the API key for target #{target} (CLOAK_KEY rotated?)"

  def health_failure_message(reason),
    do: "Pre-run check failed: #{inspect(reason)}"

  defp failure_summary(:unreachable), do: "Target unreachable"
  defp failure_summary(:auth_failed), do: "Target auth failed"
  defp failure_summary(:not_test_enabled), do: "Target not test-enabled"
  defp failure_summary(:runner_not_available), do: "Runner not available"
  defp failure_summary(_), do: "Pre-run check failed"

  @doc """
  Builds the environment for the runner scripts from a target (027) — the
  contract table in specs/027-observatory-compiled-mode/contracts/
  runner_bundle.md §B. Pure given explicit opts (`:runner_root`, `:mix_env`,
  `:release_runner?`); defaults come from the runner manifest.
  """
  def build_runner_env(%Target{} = target, test_type, opts \\ []) do
    runner_root = Keyword.get(opts, :runner_root) || Observatory.runner_root()
    mix_env = Keyword.get(opts, :mix_env) || Observatory.runner_mix_env()

    release_runner? =
      Keyword.get_lazy(opts, :release_runner?, fn -> Observatory.runner_manifest() != nil end)

    with {:ok, api_key} <- required_api_key(target, test_type) do
      env =
        [
          {"PROXY_HOST", target.proxy_host},
          {"PROXY_PORT", to_string(target.proxy_port)},
          {"PHOENIX_HOST", target.phoenix_host},
          {"PHOENIX_PORT", to_string(target.phoenix_port)},
          {"API_BASE_URL", api_base_url(target)},
          {"TEST_API_KEY", api_key},
          {"MIX_ENV", mix_env},
          {"TEST_AUTH_MODE", resolved_auth_mode(target)}
        ] ++
          tenant_env(target, test_type) ++
          proxy_node_env(target) ++
          mix_install_env(release_runner?, runner_root)

      {:ok, env}
    end
  end

  @doc """
  Snapshot of the host settings a run actually used — persisted into
  `TestRun.config["target_snapshot"]` so history survives target edits and
  deletion (FR-013).
  """
  def target_snapshot(%Target{} = target) do
    %{
      "name" => target.name,
      "proxy_host" => target.proxy_host,
      "proxy_port" => target.proxy_port,
      "phoenix_scheme" => to_string(target.phoenix_scheme),
      "phoenix_host" => target.phoenix_host,
      "phoenix_port" => target.phoenix_port
    }
  end

  defp api_base_url(%Target{} = target) do
    "#{target.phoenix_scheme}://#{target.phoenix_host}:#{target.phoenix_port}"
  end

  # FR-052: how the suites authenticate to the target's proxy. :auto = the
  # local target keeps source-IP binding (pre-027 behavior, loopback aliases
  # work there); any other host gets basic auth (portable — a remote target
  # can't see the suites' loopback source IPs). Explicit :ip/:basic/:none
  # override; :none sends no proxy credentials at all (something in front of
  # the proxy authenticates for us — e.g. the companion tunnel's client cert).
  defp resolved_auth_mode(%Target{test_auth_mode: :ip}), do: "ip"
  defp resolved_auth_mode(%Target{test_auth_mode: :basic}), do: "basic"
  defp resolved_auth_mode(%Target{test_auth_mode: :none}), do: "none"
  defp resolved_auth_mode(%Target{is_local: true}), do: "ip"
  defp resolved_auth_mode(%Target{}), do: "basic"

  defp required_api_key(%Target{} = target, test_type) do
    # Conformance suites create their fixtures (reverse site, certificate)
    # in the SYSTEM test tenant with the system key — no third credential.
    {result, which} =
      case test_type do
        :system -> {Target.get_decrypted_system_api_key(target), :system}
        :conformance -> {Target.get_decrypted_system_api_key(target), :system}
        :load -> {Target.get_decrypted_load_api_key(target), :load}
        # A download run drives the SAME tenant a load run does — it resets and
        # reconfigures its protocol settings and mints a credential on it — so
        # it carries the same key. The system key would authorise against a
        # different tenant's settings than the one the traffic is attributed to.
        :download -> {Target.get_decrypted_load_api_key(target), :load}
      end

    case result do
      {:ok, key} when is_binary(key) ->
        {:ok, key}

      {:ok, nil} ->
        Logger.error("Observatory: target #{target.name} has no #{which} API key configured")

        {:error, {:missing_api_key, which}}

      {:error, :decrypt_failed} ->
        {:error, {:decrypt_failed, which}}
    end
  end

  defp tenant_env(%Target{system_tenant_id: id} = target, :system) when is_binary(id),
    do: [{"TEST_TENANT_ID", id}] ++ system_tenant_2_env(target)

  defp tenant_env(%Target{system_tenant_id: id}, :conformance) when is_binary(id),
    do: [{"TEST_TENANT_ID", id}]

  defp tenant_env(%Target{load_tenant_id: id}, :load) when is_binary(id),
    do: [{"LOAD_TEST_TENANT_ID", id}]

  defp tenant_env(%Target{load_tenant_id: id}, :download) when is_binary(id),
    do: [{"LOAD_TEST_TENANT_ID", id}]

  defp tenant_env(_target, _test_type), do: []

  # The system suite's isolation tests need a SECOND tenant and its own
  # tenant-scoped key (an API key carries one tenant_id, so the primary key is
  # correctly refused against this tenant). Both are optional: a target without
  # them behaves exactly as before, and those tests fail loudly rather than
  # silently configuring the wrong tenant.
  defp system_tenant_2_env(%Target{system_tenant_2_id: id} = target) when is_binary(id) do
    case Target.get_decrypted_system_api_key_2(target) do
      {:ok, key} when is_binary(key) ->
        [{"TEST_TENANT_2_ID", id}, {"TEST_API_KEY_2", key}]

      _ ->
        [{"TEST_TENANT_2_ID", id}]
    end
  end

  defp system_tenant_2_env(_target), do: []

  # PROXY_NODE lets the suites RPC into the TARGET's BEAM for server
  # telemetry. Explicit telemetry_node wins; a local target without one falls
  # back to this node (preserves pre-027 dev behavior); remote targets
  # without one omit the var — the suites then skip RPC rather than reporting
  # the WRONG server's telemetry.
  defp proxy_node_env(%Target{telemetry_node: node}) when is_binary(node) and node != "",
    do: [{"PROXY_NODE", node}]

  defp proxy_node_env(%Target{is_local: true}) do
    case Node.self() do
      :nonode@nohost -> []
      node -> [{"PROXY_NODE", to_string(node)}]
    end
  end

  defp proxy_node_env(_target), do: []

  defp mix_install_env(true, runner_root),
    do: [{"MIX_INSTALL_DIR", Path.join(runner_root, ".mix_install")}]

  defp mix_install_env(false, _runner_root), do: []

  # System test execution
  defp run_system_tests(run_id, args, target) do
    actor = Alternera.SystemActor.new()
    project_root = Observatory.runner_root()

    test_files = Map.get(args, "test_files", [])

    # Validate test_files against the actual allowlist to prevent path traversal.
    # Only files matching the system_test/*_test.exs pattern are allowed.
    allowed_files = list_system_test_files()

    cmd_args =
      test_files
      |> Enum.filter(&(&1 in allowed_files))

    Logger.info(
      "Observatory TestWorker: starting system tests for run #{run_id}" <>
        if(cmd_args != [], do: " (#{length(cmd_args)} file(s))", else: "")
    )

    # Mark run as running
    log_ash_error(TestRun.start(run_id, %{}, actor: actor), "start run #{run_id}")
    # Start live output ETS entry before broadcasting, so LiveViews that receive
    # :run_started can immediately subscribe and find streaming?(run_id) == true
    LiveOutput.start_run(run_id)
    broadcast_run_started(run_id)

    try do
      do_run_system_tests(run_id, cmd_args, project_root, actor, target)
    rescue
      e ->
        stacktrace = __STACKTRACE__

        Logger.error(
          "Observatory: system test crashed for run #{run_id}: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
        )

        log_ash_error(
          complete_run(
            run_id,
            %{
              status: :error,
              finished_at: DateTime.utc_now(),
              raw_output:
                "Crashed: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
            },
            actor: actor
          ),
          "mark crashed system test run #{run_id} as error"
        )

        broadcast_run_completed(run_id)
        :ok
    end
  end

  defp do_run_system_tests(run_id, cmd_args, project_root, actor, target) do
    # Execute system tests with streaming output
    # Subtract 2 seconds to account for potential filesystem/VM clock drift
    run_started_at = System.os_time(:second) - 2

    env =
      case build_runner_env(target, :system) do
        {:ok, env} ->
          env

        {:error, reason} ->
          # Rescued by run_system_tests/3's try, which fails the run with the
          # message — a target misconfigured for THIS test type.
          raise "Cannot build runner environment: #{health_failure_message(reason)}"
      end

    {output, exit_code} =
      run_command_streaming(
        run_id,
        Path.join(project_root, "system_test/run_system_test.sh"),
        args: cmd_args,
        cd: project_root,
        env: env ++ [{"SYSTEM_TEST_RUN_ID", to_string(run_id)}]
      )

    # Try JSON results first, fall back to text parsing
    {status, counts, failure_summary} =
      case read_system_test_json(project_root, run_started_at) do
        {:ok, json_results} ->
          Logger.info("Observatory: using JSON results for system test run #{run_id}")
          process_json_system_results(run_id, json_results, exit_code, actor)

        :error ->
          Logger.warning(
            "Observatory: no JSON results found, falling back to text parsing for run #{run_id}"
          )

          process_text_system_results(run_id, output, exit_code, actor)
      end

    # Complete the run
    complete_params = %{
      status: status,
      finished_at: DateTime.utc_now(),
      total_tests: counts.total,
      passed_count: counts.passed,
      failed_count: counts.failed,
      skipped_count: counts.skipped,
      raw_output: String.slice(output, 0, 500_000)
    }

    complete_params =
      if failure_summary,
        do: Map.put(complete_params, :failure_summary, failure_summary),
        else: complete_params

    log_ash_error(
      complete_run(run_id, complete_params, actor: actor),
      "complete run #{run_id}"
    )

    # Broadcast completion
    broadcast_run_completed(run_id)

    :ok
  end

  defp read_system_test_json(project_root, run_started_at) do
    reports_dir = Path.join([project_root, "system_test", "reports"])

    case File.ls(reports_dir) do
      {:ok, files} ->
        # Find the most recent system_test_*.json file written after the run started
        recent =
          files
          |> Enum.filter(fn name ->
            String.match?(name, ~r/^system_test_\d{8}_\d{6}\.json$/) and
              case File.stat(Path.join(reports_dir, name), time: :posix) do
                {:ok, %{mtime: mtime}} -> mtime >= run_started_at
                _ -> false
              end
          end)
          |> Enum.sort(:desc)
          |> Enum.take(1)

        case recent do
          [latest] ->
            path = Path.join(reports_dir, latest)

            with {:ok, content} <- File.read(path),
                 {:ok, json} <- Jason.decode(content) do
              {:ok, json}
            else
              error ->
                Logger.error(
                  "Observatory: failed to read JSON results #{path}: #{inspect(error)}"
                )

                :error
            end

          [] ->
            :error
        end

      {:error, _} ->
        :error
    end
  end

  defp process_json_system_results(run_id, json, exit_code, actor) do
    file_results = parse_json_file_results(json)
    test_results = parse_json_test_failures(json)
    create_file_results(run_id, file_results, test_results, actor)

    counts = extract_json_counts(json)

    status =
      if counts.failed == 0 and json["status"] == "pass" and exit_code == 0,
        do: :passed,
        else: :failed

    summary = build_failure_summary(file_results)

    {status, counts, summary}
  end

  defp parse_json_file_results(json) do
    Enum.map(json["file_results"] || [], fn fr ->
      status = if fr["status"] == "pass", do: :pass, else: :fail
      duration_ms = fr["duration_ms"]

      duration_us =
        case duration_ms do
          ms when is_integer(ms) and ms > 0 -> ms * 1000
          ms when is_float(ms) and ms > 0 -> round(ms * 1000)
          _ -> nil
        end

      %{file: fr["file"], status: status, duration_us: duration_us}
    end)
  end

  defp parse_json_test_failures(json) do
    (json["file_results"] || [])
    |> Enum.filter(fn fr -> fr["status"] == "fail" and is_binary(fr["output"]) end)
    |> Enum.flat_map(fn fr -> OutputParser.parse_test_failures(fr["output"]) end)
  end

  defp extract_json_counts(json) do
    %{
      total: json["total"] || 0,
      passed: json["passed"] || 0,
      failed: json["failed"] || 0,
      skipped: json["skipped"] || 0
    }
  end

  defp process_text_system_results(run_id, output, exit_code, actor) do
    case OutputParser.parse_system_test_output(output) do
      {:ok, parsed} ->
        create_file_results(run_id, parsed.file_results, parsed.test_results, actor)

        status = if parsed.failed == 0 and exit_code == 0, do: :passed, else: :failed
        summary = build_failure_summary(parsed.file_results)
        {status, parsed, summary}

      {:error, :parse_failed} ->
        Logger.warning("Observatory: failed to parse system test output for run #{run_id}")
        status = if exit_code == 0, do: :passed, else: :failed
        {status, %{total: 0, passed: 0, failed: 0, skipped: 0}, nil}
    end
  end

  defp create_file_results(run_id, file_results, test_results, actor) do
    # Group individual test failures by their file (strip line number from "file.exs:123")
    failures_by_file =
      test_results
      |> Enum.group_by(fn result ->
        result.test_file
        |> String.split(":")
        |> List.first()
      end)

    # Files that have individual failure records
    files_with_failures = Map.keys(failures_by_file)

    # For passing files, create one TestResult per file
    # For failing files, create individual TestResult per failure
    # Build a map of file -> duration_us from file_results
    duration_by_file =
      file_results
      |> Enum.filter(&Map.has_key?(&1, :duration_us))
      |> Map.new(fn fr -> {fr.file, fr.duration_us} end)

    Enum.each(file_results, fn %{file: file, status: file_status} ->
      file_duration = Map.get(duration_by_file, file)

      if file_status == :fail and file in files_with_failures do
        # Create individual records for each failed test in this file
        failures = Map.get(failures_by_file, file, [])

        Enum.each(failures, fn failure ->
          attrs = %{
            test_run_id: run_id,
            test_file: file,
            test_name: failure.test_name,
            status: failure.status,
            error_message: failure.error_message,
            stacktrace: failure.stacktrace
          }

          attrs = if file_duration, do: Map.put(attrs, :duration_us, file_duration), else: attrs

          case TestResult.create(attrs, actor: actor) do
            {:ok, _} ->
              :ok

            {:error, error} ->
              Logger.error("Failed to create test result for run #{run_id}: #{inspect(error)}")
          end
        end)
      else
        # Passing file or failed file with no parsed failures — create file-level record.
        # If the file was marked as failed but no individual failure blocks were parsed,
        # it means the process crashed before ExUnit could record results (e.g. compile
        # error, missing require_file, exception in setup_all). Use :error to distinguish
        # this from a clean assertion failure.
        record_status = if file_status == :fail, do: :error, else: :pass

        attrs = %{
          test_run_id: run_id,
          test_file: file,
          status: record_status
        }

        attrs = if file_duration, do: Map.put(attrs, :duration_us, file_duration), else: attrs

        case TestResult.create(attrs, actor: actor) do
          {:ok, _} -> :ok
          {:error, error} -> Logger.error("Failed to create test result: #{inspect(error)}")
        end
      end
    end)
  end

  # ── Conformance suite execution (Alternera.Conformance) ──────────

  # A trigger may name several suites (the dashboard's multi-select, a
  # schedule's `suites` option). PullWorker created the run for the FIRST
  # one; each further suite gets its own run here, created right before it
  # starts — NOT up front as `:pending`, because `StuckRunCleanupWorker`
  # fails anything pending for more than five minutes and the earlier suites
  # take longer than that. Suites run one after another: they all dial the
  # same listeners, so concurrency would just make them flaky. The run rows
  # share trigger/target/schedule/git attribution and `config["suites"]`,
  # so the batch is recognisable in history.
  defp run_conformance_tests(run_id, args, target) do
    actor = Alternera.SystemActor.new()
    project_root = Observatory.runner_root()
    [suite | rest] = Conformance.requested_suites(args)

    run_conformance_suite(run_id, suite, args, project_root, actor, target)

    _last_run_id =
      Enum.reduce_while(rest, run_id, fn follow_on_suite, previous_id ->
        if batch_aborted?(previous_id, actor) do
          Logger.info(
            "Observatory: conformance batch stopped after run #{previous_id} was aborted " <>
              "(#{length(rest)} suite(s) not started)"
          )

          {:halt, previous_id}
        else
          case create_follow_on_conformance_run(run_id, follow_on_suite, actor) do
            {:ok, follow_on_id} ->
              run_conformance_suite(
                follow_on_id,
                follow_on_suite,
                Map.put(args, "suite", follow_on_suite),
                project_root,
                actor,
                target
              )

              {:cont, follow_on_id}

            :error ->
              {:cont, previous_id}
          end
        end
      end)

    :ok
  end

  @doc false
  # Was the run the batch just finished ABORTED?
  #
  # An abort means "stop this", not "skip to the next one" — without this the
  # operator had to abort each remaining suite or protocol in turn as the
  # batch cheerfully created them. A run that merely FAILED does not stop the
  # batch: the remaining suites are independent evidence and the operator
  # asked for them.
  def batch_aborted?(run_id, actor) do
    case Ash.get(TestRun, run_id, actor: actor, error?: false) do
      {:ok, %TestRun{status: :cancelled}} -> true
      _other -> false
    end
  end

  @doc false
  # The run for a later suite of a multi-suite batch: same trigger, target,
  # schedule and git attribution as the batch's first run; `config` carries
  # the batch's `suites` with `suite` swapped, minus the first run's own
  # outcome (`diff`/`selection`, which its completion wrote).
  def create_follow_on_conformance_run(run_id, suite, actor) do
    with {:ok, %TestRun{} = first} <- Ash.get(TestRun, run_id, actor: actor, error?: false),
         {:ok, run} <-
           TestRun.create(
             %{
               type: :conformance,
               protocol: suite,
               trigger: first.trigger,
               git_sha: first.git_sha,
               git_branch: first.git_branch,
               git_commit_message: first.git_commit_message,
               target_id: first.target_id,
               schedule_id: first.schedule_id,
               self_update_ran: first.self_update_ran,
               config:
                 (first.config || %{})
                 |> Map.put("suite", suite)
                 |> Map.drop(["diff", "selection"])
             },
             actor: actor
           ) do
      broadcast_run_created(run.id)
      {:ok, run.id}
    else
      other ->
        Logger.error(
          "Observatory: failed to create follow-on conformance run for suite #{suite} " <>
            "after run #{run_id}: #{inspect(other)}"
        )

        :error
    end
  end

  defp run_conformance_suite(run_id, suite, args, project_root, actor, target) do
    Logger.info("Observatory TestWorker: starting conformance suite #{suite} for run #{run_id}")

    log_ash_error(TestRun.start(run_id, %{}, actor: actor), "start run #{run_id}")
    LiveOutput.start_run(run_id)
    broadcast_run_started(run_id)

    try do
      do_run_conformance_tests(run_id, suite, args, project_root, actor, target)
    rescue
      e ->
        stacktrace = __STACKTRACE__

        Logger.error(
          "Observatory: conformance suite #{suite} crashed for run #{run_id}: " <>
            "#{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
        )

        log_ash_error(
          complete_run(
            run_id,
            %{
              status: :error,
              finished_at: DateTime.utc_now(),
              raw_output:
                "Crashed: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}",
              failure_summary: "Run crashed: #{String.slice(Exception.message(e), 0, 80)}"
            },
            actor: actor
          ),
          "mark crashed conformance run #{run_id} as error"
        )

        broadcast_run_completed(run_id)
        :ok
    end
  end

  defp do_run_conformance_tests(run_id, suite, args, project_root, actor, target) do
    # Subtract 2 seconds to account for potential filesystem/VM clock drift
    run_started_at = System.os_time(:second) - 2

    # Each precondition raises with the SAME message the pre-run triage would
    # use, so the run history reads consistently. Rescued by
    # run_conformance_tests/3, which marks the run :error.
    unless Conformance.valid_suite?(suite),
      do: raise(health_failure_message({:unknown_conformance_suite, suite}))

    unless Conformance.runner_available?(project_root),
      do: raise(health_failure_message(:conformance_runner_not_available))

    unless Conformance.suite_available?(suite, project_root),
      do:
        raise(
          health_failure_message(
            {:conformance_suite_unavailable, Conformance.unavailable_reason(suite, project_root)}
          )
        )

    unless target.is_local,
      do: raise(health_failure_message(:conformance_requires_local_target))

    env =
      case build_runner_env(target, :conformance) do
        {:ok, env} ->
          env

        {:error, reason} ->
          raise "Cannot build runner environment: #{health_failure_message(reason)}"
      end

    {output, exit_code} =
      run_command_streaming(
        run_id,
        Path.join(project_root, "conformance/run_conformance.sh"),
        args: [suite],
        cd: project_root,
        env: env ++ conformance_env(args) ++ [{"CONFORMANCE_RUN_ID", to_string(run_id)}]
      )

    run = Ash.get!(TestRun, run_id, actor: actor)

    complete_params =
      case read_conformance_report(project_root, suite, run_started_at) do
        {:ok, report} ->
          processed = process_conformance_report(run, report, actor)

          %{
            status: processed.status,
            total_tests: processed.counts.total,
            passed_count: processed.counts.passed,
            failed_count: processed.counts.failed,
            skipped_count: processed.counts.skipped,
            failure_summary: processed.failure_summary,
            config:
              (run.config || %{})
              |> Map.put("diff", processed.diff)
              |> Map.put("selection", processed.selection)
          }

        :error ->
          Logger.error(
            "Observatory: conformance suite #{suite} produced no report for run #{run_id} " <>
              "(exit #{exit_code})"
          )

          %{
            status: :error,
            total_tests: 0,
            passed_count: 0,
            failed_count: 0,
            skipped_count: 0,
            failure_summary: "No conformance report produced (exit #{exit_code})"
          }
      end

    complete_params =
      Map.merge(complete_params, %{
        finished_at: DateTime.utc_now(),
        raw_output: String.slice(output, 0, 500_000)
      })

    log_ash_error(
      complete_run(run_id, complete_params, actor: actor),
      "complete conformance run #{run_id}"
    )

    broadcast_run_completed(run_id)
    :ok
  end

  @doc false
  # Optional per-run knobs travelling in the job args (PullWorker keeps
  # them from the trigger). Suites disagree on what a "case" is called —
  # h2spec takes spec sections, Autobahn takes case-id globs — so the
  # worker passes both spellings and each suite script reads the one it
  # understands. `H2SPEC_SECTIONS` stays for shell users and older
  # triggers.
  def conformance_env(args) do
    cases = env_patterns(args, ["cases", "sections"])
    exclude = env_patterns(args, ["exclude_cases"])

    [
      {"CONFORMANCE_CASES", cases},
      {"CONFORMANCE_EXCLUDE_CASES", exclude},
      {"H2SPEC_SECTIONS", cases}
    ]
    |> Enum.reject(fn {_name, value} -> value == "" end)
  end

  defp env_patterns(args, keys) do
    Enum.find_value(keys, "", fn key ->
      case Map.get(args, key) do
        list when is_list(list) and list != [] -> safe_patterns(list, key)
        value when is_binary(value) and value != "" -> safe_patterns([value], key)
        _ -> nil
      end
    end)
  end

  # The MCP tool refuses a bad pattern up front; this is the second line
  # for job args that reach the worker another way. A token h2spec would
  # read as a flag is dropped, not passed on (see
  # `Conformance.valid_case_pattern?/1`).
  defp safe_patterns(values, key) do
    {valid, invalid} =
      values
      |> Enum.flat_map(fn
        value when is_binary(value) -> String.split(value, ~r/[\s,]+/, trim: true)
        other -> [other]
      end)
      |> Enum.split_with(&Conformance.valid_case_pattern?/1)

    if invalid != [] do
      Logger.error(
        "Observatory: dropped #{length(invalid)} invalid conformance #{key} pattern(s): #{inspect(invalid)}"
      )
    end

    Enum.join(valid, " ")
  end

  defp read_conformance_report(project_root, suite, run_started_at) do
    reports_dir = Conformance.reports_dir(project_root)
    regex = Conformance.report_file_regex(suite)

    with {:ok, files} <- File.ls(reports_dir),
         [latest | _] <-
           files
           |> Enum.filter(fn name ->
             Regex.match?(regex, name) and
               case File.stat(Path.join(reports_dir, name), time: :posix) do
                 {:ok, %{mtime: mtime}} -> mtime >= run_started_at
                 _ -> false
               end
           end)
           |> Enum.sort(:desc) do
      path = Path.join(reports_dir, latest)

      with {:ok, content} <- File.read(path),
           {:ok, json} <- Jason.decode(content) do
        {:ok, json}
      else
        error ->
          Logger.error(
            "Observatory: failed to read conformance report #{path}: #{inspect(error)}"
          )

          :error
      end
    else
      [] -> :error
      {:error, _} -> :error
    end
  end

  @doc """
  Stores a conformance report's cases as `TestResult` rows for `run` and
  derives the run outcome: `%{status, counts, failure_summary, diff}`.

    * `status` — `:error` when the suite could not run (`report["status"]
      == "error"`), `:passed` when no case failed, else `:failed`. A
      conformance run is a dashboard, not a gate: `:failed` here means
      "has red cases", and the interesting signal is `diff`.
    * `diff` — movement of the failing set against the previous completed
      run of the same suite and target (`%{"previous_run_id",
      "previous_failed_count", "new_failures" => [ids], "fixed" => [ids]}`),
      or nil when there is no previous run.

  Public so the report → rows → diff path is unit-testable without the
  runner script.
  """
  def process_conformance_report(%TestRun{} = run, report, actor) do
    cases = report["cases"] || []
    create_conformance_results(run.id, cases, actor)

    counts = conformance_counts(report, cases)
    selection = normalize_selection(report["selection"])

    if report["status"] == "error" do
      %{
        status: :error,
        counts: counts,
        failure_summary: report["error"] || "Conformance suite could not run",
        diff: nil,
        selection: selection
      }
    else
      failed_ids = cases |> Enum.filter(&(&1["status"] == "fail")) |> MapSet.new(& &1["id"])
      diff = conformance_diff(run, failed_ids, selection, actor)

      if counts.failed == 0 do
        %{status: :passed, counts: counts, failure_summary: nil, diff: diff, selection: selection}
      else
        %{
          status: :failed,
          counts: counts,
          failure_summary: "#{counts.failed} failing case(s)" <> diff_suffix(diff),
          diff: diff,
          selection: selection
        }
      end
    end
  end

  @doc false
  # What the run was ASKED to execute. `%{"cases" => [], "exclude" => []}`
  # means the whole suite, which is also what a report predating the field
  # meant. Sorted so two equal selections compare equal.
  def normalize_selection(selection) do
    %{
      "cases" => selection_patterns(selection, "cases"),
      "exclude" => selection_patterns(selection, "exclude")
    }
  end

  defp selection_patterns(%{} = selection, key) do
    selection |> Map.get(key) |> List.wrap() |> Enum.map(&to_string/1) |> Enum.sort()
  end

  defp selection_patterns(_selection, _key), do: []

  defp conformance_counts(report, cases) do
    count = fn status -> Enum.count(cases, &(&1["status"] == status)) end

    %{
      total: report["total"] || length(cases),
      passed: report["passed"] || count.("pass"),
      failed: report["failed"] || count.("fail"),
      skipped: report["skipped"] || count.("skip")
    }
  end

  defp diff_suffix(nil), do: ""

  # Both counts are rendered "+N": the sign is not a delta on some signed
  # quantity, it just marks a count that moved, and the WORD carries the
  # direction (the run list colours them red/green for the same reason). A
  # "−N fixed" reads coherently next to this function's own "N failing
  # case(s)", but the run-list badge puts the same string after a PASS count
  # ("✗ 137/159"), where a minus says the opposite of what happened.
  defp diff_suffix(%{"new_failures" => new, "fixed" => fixed}) do
    parts =
      [
        if(new != [], do: "+#{length(new)} new"),
        if(fixed != [], do: "+#{length(fixed)} fixed")
      ]
      |> Enum.reject(&is_nil/1)

    if parts == [], do: " (unchanged)", else: " (#{Enum.join(parts, ", ")})"
  end

  defp create_conformance_results(run_id, cases, actor) do
    Enum.each(cases, fn c ->
      attrs = %{
        test_run_id: run_id,
        test_file: c["id"],
        test_name: c["title"],
        status: conformance_case_status(c["status"]),
        error_message: c["detail"]
      }

      attrs =
        case c["duration_ms"] do
          ms when is_integer(ms) -> Map.put(attrs, :duration_us, ms * 1000)
          ms when is_float(ms) -> Map.put(attrs, :duration_us, round(ms * 1000))
          _ -> attrs
        end

      case TestResult.create(attrs, actor: actor) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to create conformance result #{c["id"]} for run #{run_id}: #{inspect(error)}"
          )
      end
    end)
  end

  defp conformance_case_status("pass"), do: :pass
  defp conformance_case_status("fail"), do: :fail
  defp conformance_case_status("skip"), do: :skip
  defp conformance_case_status(_), do: :error

  # Previous completed run of the same suite against the same target (by
  # snapshot NAME, so history survives target edits), excluding this run.
  defp conformance_diff(%TestRun{} = run, failed_ids, selection, actor) do
    case previous_conformance_run(run, selection, actor) do
      nil -> nil
      previous -> build_conformance_diff(previous, failed_ids, actor)
    end
  end

  # The comparison is only meaningful against a run that executed the SAME
  # set of cases: diffing a `--cases "6.*"` run against a full one would
  # report every case it never ran as "fixed". Candidates are scanned
  # newest-first rather than filtered in SQL, so a subset run in the middle
  # of the history does not break the chain for the full runs around it.
  defp previous_conformance_run(%TestRun{} = run, selection, actor) do
    run
    |> conformance_history(actor)
    |> Enum.find(fn previous ->
      normalize_selection(get_in(previous.config || %{}, ["selection"])) == selection
    end)
  end

  @conformance_history_depth 25

  defp conformance_history(%TestRun{} = run, actor) do
    run_id = run.id
    suite = run.protocol
    target_name = get_in(run.config || %{}, ["target_snapshot", "name"])

    query =
      TestRun
      |> Ash.Query.filter(
        type == :conformance and protocol == ^suite and status in [:passed, :failed] and
          id != ^run_id
      )
      |> Ash.Query.sort(finished_at: :desc)
      |> Ash.Query.limit(@conformance_history_depth)

    query =
      if is_binary(target_name) do
        Ash.Query.filter(
          query,
          fragment("(config->'target_snapshot'->>'name') = ?", ^target_name)
        )
      else
        query
      end

    case Ash.read(query, actor: actor) do
      {:ok, runs} ->
        runs

      {:error, error} ->
        Logger.error(
          "Observatory: failed to find previous conformance run for #{run_id}: #{inspect(error)}"
        )

        []
    end
  end

  defp build_conformance_diff(previous, failed_ids, actor) do
    case TestResult.failures_by_run(previous.id, actor: actor) do
      {:ok, failures} ->
        previous_failed = MapSet.new(failures, & &1.test_file)

        %{
          "previous_run_id" => previous.id,
          "previous_failed_count" => MapSet.size(previous_failed),
          "new_failures" => failed_ids |> MapSet.difference(previous_failed) |> Enum.sort(),
          "fixed" => previous_failed |> MapSet.difference(failed_ids) |> Enum.sort()
        }

      {:error, error} ->
        Logger.error(
          "Observatory: failed to load previous conformance results for run " <>
            "#{previous.id}: #{inspect(error)}"
        )

        nil
    end
  end

  # Download run execution (037)
  #
  # A download run resolves a large Maven dependency tree twice — direct and
  # through the proxy — and SHA-256 compares the two. One run per protocol:
  # the runner writes one report per protocol, and a run holds one verdict.
  # "both" therefore chains a second run the way a multi-suite conformance
  # batch does, and the second runs EVEN IF the first failed — the two legs
  # are independent evidence. An ABORT is different: it stops the batch.
  defp run_download_tests(run_id, args, target) do
    actor = Alternera.SystemActor.new()
    project_root = Observatory.runner_root()
    [protocol | rest] = requested_download_protocols(args)

    run_download_protocol(run_id, protocol, project_root, actor, target)

    _last_run_id =
      Enum.reduce_while(rest, run_id, fn follow_on_protocol, previous_id ->
        if batch_aborted?(previous_id, actor) do
          Logger.info(
            "Observatory: download batch stopped after run #{previous_id} was aborted " <>
              "(#{length(rest)} protocol(s) not started)"
          )

          {:halt, previous_id}
        else
          case create_follow_on_download_run(run_id, follow_on_protocol, actor) do
            {:ok, follow_on_id} ->
              run_download_protocol(follow_on_id, follow_on_protocol, project_root, actor, target)
              {:cont, follow_on_id}

            :error ->
              {:cont, previous_id}
          end
        end
      end)

    :ok
  end

  @doc false
  # The protocols a job asks for, in display order. Anything unrecognised
  # falls back to the first protocol rather than running nothing at all.
  def requested_download_protocols(args) do
    case Map.get(args, "protocol") do
      "both" ->
        Download.protocols()

      protocol when is_binary(protocol) ->
        if Download.protocol?(protocol), do: [protocol], else: [hd(Download.protocols())]

      list when is_list(list) ->
        Enum.filter(list, &Download.protocol?/1)

      _ ->
        [hd(Download.protocols())]
    end
    |> case do
      [] -> [hd(Download.protocols())]
      protocols -> protocols
    end
  end

  @doc false
  # The run for the second leg of a "both" request: same trigger, target,
  # schedule and git attribution as the first, and a link back from it.
  def create_follow_on_download_run(run_id, protocol, actor) do
    with {:ok, %TestRun{} = first} <- Ash.get(TestRun, run_id, actor: actor, error?: false),
         {:ok, run} <-
           TestRun.create(
             %{
               type: :download,
               protocol: protocol,
               trigger: first.trigger,
               git_sha: first.git_sha,
               git_branch: first.git_branch,
               git_commit_message: first.git_commit_message,
               target_id: first.target_id,
               schedule_id: first.schedule_id,
               self_update_ran: first.self_update_ran,
               config:
                 (first.config || %{})
                 |> Map.put("protocol", protocol)
                 |> Map.drop(["download", "follow_on_run_id"])
             },
             actor: actor
           ) do
      broadcast_run_created(run.id)
      record_follow_on_link(run_id, run.id, actor)
      {:ok, run.id}
    else
      other ->
        Logger.error(
          "Observatory: failed to create follow-on download run for protocol #{protocol} " <>
            "after run #{run_id}: #{inspect(other)}"
        )

        :error
    end
  end

  # The first run has already completed by the time its follow-on exists, so
  # the link is written with an update rather than at completion time.
  defp record_follow_on_link(run_id, follow_on_id, actor) do
    with {:ok, %TestRun{} = first} <- Ash.get(TestRun, run_id, actor: actor, error?: false) do
      log_ash_error(
        TestRun.link_follow_on(
          first,
          %{config: Map.put(first.config || %{}, "follow_on_run_id", follow_on_id)},
          actor: actor
        ),
        "link follow-on download run #{follow_on_id} to #{run_id}"
      )
    end
  end

  defp run_download_protocol(run_id, protocol, project_root, actor, target) do
    Logger.info("Observatory TestWorker: starting download run #{run_id} (#{protocol})")

    log_ash_error(TestRun.start(run_id, %{}, actor: actor), "start run #{run_id}")
    LiveOutput.start_run(run_id)
    broadcast_run_started(run_id)

    try do
      do_run_download_tests(run_id, protocol, project_root, actor, target)
    rescue
      e ->
        stacktrace = __STACKTRACE__

        Logger.error(
          "Observatory: download run #{run_id} (#{protocol}) crashed: " <>
            "#{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
        )

        log_ash_error(
          complete_run(
            run_id,
            %{
              status: :error,
              finished_at: DateTime.utc_now(),
              raw_output:
                "Crashed: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}",
              failure_summary: "Run crashed: #{String.slice(Exception.message(e), 0, 80)}"
            },
            actor: actor
          ),
          "mark crashed download run #{run_id} as error"
        )

        broadcast_run_completed(run_id)
        :ok
    end
  end

  defp do_run_download_tests(run_id, protocol, project_root, actor, target) do
    # Subtract 2 seconds to account for filesystem/VM clock drift, as the
    # conformance reader does.
    run_started_at = System.os_time(:second) - 2

    # Preconditions raise with the same message the pre-run triage uses, and
    # are checked BEFORE the runner touches a tenant setting (FR-007).
    unless Download.protocol?(protocol),
      do: raise(health_failure_message({:unknown_download_protocol, protocol}))

    unless Download.suite_available?(project_root),
      do: raise(health_failure_message(:download_runner_not_available))

    unless Download.prerequisites_met?(project_root),
      do:
        raise(
          health_failure_message(
            {:download_unavailable, Download.unavailable_reason(project_root)}
          )
        )

    env =
      case build_runner_env(target, :download) do
        {:ok, env} ->
          env

        {:error, reason} ->
          raise "Cannot build runner environment: #{health_failure_message(reason)}"
      end

    {output, exit_code} =
      run_command_streaming(
        run_id,
        Path.join(project_root, "download_test/run_download_test.sh"),
        args: ["--protocol", protocol],
        cd: project_root,
        env: env ++ [{"DOWNLOAD_RUN_ID", to_string(run_id)}]
      )

    run = Ash.get!(TestRun, run_id, actor: actor)

    complete_params =
      case read_download_report(project_root, protocol, run_started_at) do
        {:ok, report} ->
          processed = process_download_report(run, report, actor)

          %{
            status: processed.status,
            total_tests: processed.counts.total,
            passed_count: processed.counts.passed,
            failed_count: processed.counts.failed,
            skipped_count: processed.counts.skipped,
            failure_summary: processed.failure_summary,
            config: Map.put(run.config || %{}, "download", processed.download)
          }

        :error ->
          Logger.error(
            "Observatory: download run #{run_id} (#{protocol}) produced no report " <>
              "(exit #{exit_code})"
          )

          %{
            status: :error,
            total_tests: 0,
            passed_count: 0,
            failed_count: 0,
            skipped_count: 0,
            failure_summary: "No download report produced (exit #{exit_code})"
          }
      end

    complete_params =
      Map.merge(complete_params, %{
        finished_at: DateTime.utc_now(),
        raw_output: String.slice(output, 0, 500_000)
      })

    log_ash_error(
      complete_run(run_id, complete_params, actor: actor),
      "complete download run #{run_id}"
    )

    broadcast_run_completed(run_id)
    :ok
  end

  @doc false
  # Finds THIS run's report: the reports directory, the protocol's own prefix,
  # and an mtime after the run started. All three matter — a stale report from
  # an earlier run, or the other protocol's report from the same batch, would
  # otherwise be read as this run's verdict.
  def read_download_report(project_root, protocol, run_started_at) do
    reports_dir = Download.reports_dir(project_root)
    prefix = Download.report_prefix(protocol)

    with {:ok, files} <- File.ls(reports_dir),
         [latest | _] <-
           files
           |> Enum.filter(fn name ->
             String.starts_with?(name, prefix) and String.ends_with?(name, ".json") and
               case File.stat(Path.join(reports_dir, name), time: :posix) do
                 {:ok, %{mtime: mtime}} -> mtime >= run_started_at
                 _ -> false
               end
           end)
           |> Enum.sort(:desc) do
      path = Path.join(reports_dir, latest)

      with {:ok, content} <- File.read(path),
           {:ok, json} <- Jason.decode(content) do
        {:ok, json}
      else
        error ->
          Logger.error("Observatory: failed to read download report #{path}: #{inspect(error)}")
          :error
      end
    else
      [] -> :error
      {:error, _} -> :error
    end
  end

  @doc """
  Stores a download report's failing artifacts as `TestResult` rows for `run`
  and derives the run outcome: `%{status, counts, failure_summary, download}`.

    * `status` — `:error` when no comparison was possible (`status: "error"`,
      or a report we cannot trust), `:passed` when every compared artifact
      matched, `:failed` when any differed. That three-way split is the point:
      an unreachable Maven Central produced no baseline, and reporting it as
      corruption would be a lie.
    * `counts` — taken from the report's `summary`, never from
      `length(failures)`. The summary is what the verifier computed over the
      whole tree; a disagreement between the two is logged rather than
      silently resolved.
    * Only FAILING artifacts become rows. A passing run compares ~1200
      artifacts and the useful record of that is the count.

  Public so the report → rows → outcome path is unit-testable without the
  runner script.
  """
  def process_download_report(%TestRun{} = run, report, actor) do
    cond do
      report["schema"] != @download_report_schema ->
        download_error(
          "Unsupported download report schema #{inspect(report["schema"])} " <>
            "(expected #{@download_report_schema})"
        )

      is_binary(run.protocol) and is_binary(report["protocol"]) and
          report["protocol"] != run.protocol ->
        download_error(
          "Download report protocol #{inspect(report["protocol"])} does not match " <>
            "this run's protocol #{inspect(run.protocol)}"
        )

      report["status"] == "error" ->
        %{
          status: :error,
          counts: download_counts(report),
          failure_summary: report["error"] || "Download run could not compare",
          download: download_figures(report)
        }

      true ->
        complete_download_report(run, report, actor)
    end
  end

  defp complete_download_report(%TestRun{} = run, report, actor) do
    failures = report["failures"] || []
    counts = download_counts(report)

    if counts.failed != length(failures) do
      Logger.error(
        "Observatory: download report for run #{run.id} — summary and failure list " <>
          "disagree (summary #{counts.failed}, listed #{length(failures)})"
      )
    end

    create_download_results(run.id, failures, actor)

    if counts.failed == 0 do
      %{status: :passed, counts: counts, failure_summary: nil, download: download_figures(report)}
    else
      %{
        status: :failed,
        counts: counts,
        failure_summary: "#{counts.failed} of #{counts.total} artifacts differ",
        download: download_figures(report)
      }
    end
  end

  defp download_error(message) do
    Logger.error("Observatory: #{message}")

    %{
      status: :error,
      counts: %{total: 0, passed: 0, failed: 0, skipped: 0},
      failure_summary: message,
      download: %{}
    }
  end

  defp download_counts(report) do
    summary = report["summary"] || %{}

    failed =
      (summary["missing_files"] || 0) + (summary["unexpected_files"] || 0) +
        (summary["mismatched_files"] || 0)

    %{
      total: summary["total_files"] || 0,
      passed: summary["matching_files"] || 0,
      failed: failed,
      # A download run skips nothing: an artifact is either compared or
      # excluded by name before the comparison begins.
      skipped: 0
    }
  end

  defp download_figures(report) do
    Map.take(report, [
      "summary",
      "performance",
      "excluded_patterns",
      "artifact_set",
      "runner",
      "target"
    ])
  end

  defp create_download_results(run_id, failures, actor) do
    Enum.each(failures, fn failure ->
      params = %{
        test_run_id: run_id,
        test_file: failure["file"],
        test_name: failure["reason"],
        status: :fail,
        error_message: download_hash_detail(failure)
      }

      case TestResult.create(params, actor: actor) do
        {:ok, _result} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Failed to create download result #{failure["file"]} for run #{run_id}: " <>
              "#{inspect(error)}"
          )
      end
    end)
  end

  # An em dash, not an empty string: the absent side of a missing or
  # unexpected artifact must read as absent rather than as a blank hash.
  defp download_hash_detail(failure) do
    "direct=#{failure["direct_hash"] || "—"} proxy=#{failure["proxy_hash"] || "—"}"
  end

  # Load test execution (US-012)
  defp run_load_tests(run_id, args, target) do
    actor = Alternera.SystemActor.new()
    project_root = Observatory.runner_root()

    Logger.info("Observatory TestWorker: starting load tests for run #{run_id}")

    # ⚠️ The batch parent is STARTED, not left pending for the duration.
    # Pending it was invisible to the run list, exempt from nothing, and — the
    # part that mattered — not what "abort the running load test" resolved to,
    # so an abort hit one child while the parent carried on to the next
    # protocol. It is also what the 5-minute pending timeout would otherwise
    # have failed halfway through a long batch.
    log_ash_error(TestRun.start(run_id, %{}, actor: actor), "start load batch #{run_id}")
    broadcast_run_started(run_id)

    # Validate prerequisites before starting any load tests
    with {:ok, tenant_id} <- load_tenant_id(target),
         {:ok, _api_key} <- required_api_key(target, :load) do
      do_run_load_tests(run_id, tenant_id, target, project_root, actor, args)
    else
      {:error, reason} ->
        Logger.error("Observatory: load test prerequisites not met: #{inspect(reason)}")
        message = "Load test prerequisites not met: #{inspect(reason)}"

        log_ash_error(
          complete_run(
            run_id,
            %{
              status: :error,
              finished_at: DateTime.utc_now(),
              raw_output: message,
              failure_summary: "Prerequisites not met"
            },
            actor: actor
          ),
          "complete run #{run_id} (prerequisites)"
        )

        # No sub-run exists yet, so the hidden wrapper parent would be the
        # only trace of this failure.
        record_invisible_load_failure(run_id, args, message, "Prerequisites not met", actor)

        broadcast_run_completed(run_id)
        :ok
    end
  end

  # An abort stops the BATCH, not just the combination that happened to be
  # running: without this the operator aborted one protocol and the loop
  # calmly started the next, over and over.
  defp run_load_combinations(combinations, run_id, load_test_opts, project_root, actor) do
    combinations
    |> Enum.reduce_while([], fn {protocol, payload, axes}, acc ->
      if batch_aborted?(run_id, actor) do
        Logger.info(
          "Observatory: load batch #{run_id} aborted, " <>
            "#{length(combinations) - length(acc)} combination(s) not started"
        )

        {:halt, acc}
      else
        # Reset server metrics before each run so the after-snapshot
        # contains only this run's data (not cumulative from prior runs)
        PerformanceMetrics.reset()

        result =
          run_load_test_protocol(protocol, payload, axes, load_test_opts, project_root, actor)

        {:cont, [result | acc]}
      end
    end)
    |> Enum.reverse()
  end

  # An empty batch is recorded as a visible failed sub-run (the UI hides the
  # wrapper parent), and the message names the likely cause.
  defp load_batch_output([], run_id, protocols, payloads, args, actor) do
    message =
      "Load run executed NOTHING: protocols=#{inspect(protocols)} " <>
        "payloads=#{inspect(payloads)} (requested protocols=" <>
        "#{inspect(Map.get(args, "protocols"))}, payloads=" <>
        "#{inspect(Map.get(args, "payloads"))}). Protocols not in " <>
        "Observatory.protocols/0 are dropped silently — a requested name " <>
        "missing from the resolved list is the cause."

    summary = "No protocol/payload combination to run"
    Logger.error("Observatory: #{message} (run #{run_id})")
    record_invisible_load_failure(run_id, args, message, summary, actor)
    {message, summary}
  end

  defp load_batch_output(_results, _run_id, protocols, payloads, _args, _actor) do
    {"Load tests completed for protocols: #{Enum.join(protocols, ", ")}, " <>
       "payloads: #{Enum.join(payloads, ", ")}", nil}
  end

  defp parent_attribution(run_id, actor) do
    case Ash.get(TestRun, run_id, actor: actor, error?: false) do
      {:ok, %TestRun{} = run} -> run
      _ -> %{trigger: :manual, schedule_id: nil, self_update_ran: nil}
    end
  end

  defp do_run_load_tests(run_id, tenant_id, target, project_root, actor, args) do
    case Map.get(args, "preset") do
      preset when is_binary(preset) ->
        if Map.has_key?(Observatory.presets(), preset) do
          run_load_batch(
            run_id,
            tenant_id,
            target,
            project_root,
            actor,
            Observatory.expand_preset(args)
          )
        else
          fail_unknown_preset(run_id, preset, args, actor)
        end

      _no_preset ->
        run_load_batch(run_id, tenant_id, target, project_root, actor, args)
    end
  end

  # A preset nobody defined is a failure, visible like any other load
  # failure that happens before the first sub-run exists.
  defp fail_unknown_preset(run_id, preset, args, actor) do
    message =
      "Unknown load preset #{inspect(preset)}; known: #{Enum.join(Map.keys(Observatory.presets()), ", ")}"

    Logger.error("Observatory: #{message} (run #{run_id})")
    record_invisible_load_failure(run_id, args, message, "Unknown preset", actor)

    log_ash_error(
      complete_run(
        run_id,
        %{
          status: :failed,
          finished_at: DateTime.utc_now(),
          raw_output: message,
          failure_summary: "Unknown preset"
        },
        actor: actor
      ),
      "complete parent load run #{run_id}"
    )

    broadcast_run_completed(run_id)
    :ok
  end

  defp run_load_batch(run_id, tenant_id, target, project_root, actor, args) do
    protocols = protocols_from_args(args)
    payloads = payloads_from_args(args)

    # Requested vs accepted, always recorded: `protocols_from_args/1` silently
    # DROPS anything not in `Observatory.protocols/0`, so a name the caller
    # believes in can vanish here with no other trace.
    Logger.info(
      "Observatory: load run #{run_id} resolved protocols=#{inspect(protocols)} " <>
        "payloads=#{inspect(payloads)} (requested protocols=#{inspect(Map.get(args, "protocols"))})"
    )

    # Inherit trigger + 027 attribution from the parent run so sub-runs
    # reflect the actual trigger source, target, and schedule
    parent = parent_attribution(run_id, actor)

    scenarios = Map.get(args, "scenarios") || configured_scenarios()
    warmup = Map.get(args, "warmup") || configured_warmup_rounds()

    multiplier =
      checked_multiplier(Map.get(args, "multiplier") || configured_multiplier(), run_id)

    methods = methods_from_args(args)

    Logger.info(
      "Observatory: load run #{run_id} resolved methods=#{inspect(methods)} " <>
        "(requested methods=#{inspect(Map.get(args, "methods"))})"
    )

    load_test_opts = %{
      scenarios: scenarios,
      warmup: warmup,
      multiplier: multiplier,
      methods: methods,
      trigger: parent.trigger,
      schedule_id: parent.schedule_id,
      self_update_ran: parent.self_update_ran,
      tenant_id: tenant_id,
      target: target,
      parent_run_id: run_id,
      replicates: replicates_from_args(args),
      ceilings: ceilings_from_args(args),
      large_table: large_table_from_args(args)
    }

    axes = pipeline_axes(args)

    combinations =
      for protocol <- protocols,
          payload <- payloads,
          axis <- axes,
          axis_fits?(axis, protocol),
          do: {protocol, payload, axis}

    results = run_load_combinations(combinations, run_id, load_test_opts, project_root, actor)

    # Determine parent status from sub-run outcomes.
    #
    # An EMPTY result set is a failure, not a pass. With no protocols (or no
    # payloads) the comprehension above never runs, so `Enum.all?/2` on `[]`
    # returns true and the run would complete green having executed nothing.
    # Whatever emptied the list (a protocol the caller asked for that
    # `Observatory.protocols/0` does not know) is a real failure and must say
    # so — and since the UI hides wrapper parents, `record_empty_load_run/6`
    # records it as a visible failed sub-run.
    all_ok = results != [] and Enum.all?(results, &(&1 == :ok))
    parent_status = if all_ok, do: :passed, else: :failed

    {raw_output, failure_summary} =
      load_batch_output(results, run_id, protocols, payloads, args, actor)

    # Complete the original run reflecting aggregate outcome
    log_ash_error(
      complete_run(
        run_id,
        %{
          status: parent_status,
          finished_at: DateTime.utc_now(),
          raw_output: raw_output,
          failure_summary: failure_summary
        },
        actor: actor
      ),
      "complete parent load run #{run_id}"
    )

    broadcast_run_completed(run_id)

    :ok
  end

  @doc """
  Makes a load run's failure visible in the UI when it produced no sub-runs.

  A load run is displayed through its per-protocol sub-runs; the parent is a
  `protocol: nil` wrapper that the Observatory list hides unconditionally. So
  any load failure that happens BEFORE the first sub-run exists — a pre-run
  health/target check, missing prerequisites, or a resolution that yields zero
  protocol/payload combinations — completes the parent and leaves nothing on
  screen. The run is then invisible permanently, not just until reload.

  This records the failure as a regular failed sub-run carrying the REQUESTED
  protocol/payload names (resolution may have emptied the real ones, so what
  the caller ASKED for is the informative thing to show). Attribution is
  copied from the parent, which is also how a `:system` parent is detected and
  skipped — those are visible on their own.

  Returns `{:ok, run}`, `:ok` when no row was needed, or `{:error, reason}`.
  Public for tests.
  """
  def record_invisible_load_failure(parent_run_id, args, message, failure_summary, actor) do
    case Ash.get(TestRun, parent_run_id, actor: actor, error?: false) do
      {:ok, %TestRun{type: :load} = parent} ->
        do_record_invisible_load_failure(parent, args, message, failure_summary, actor)

      # System runs render their parent directly — nothing to surface.
      {:ok, %TestRun{}} ->
        :ok

      other ->
        Logger.error(
          "Observatory: cannot record visible failure for run #{parent_run_id}: #{inspect(other)}"
        )

        :ok
    end
  end

  defp do_record_invisible_load_failure(parent, args, message, failure_summary, actor) do
    attrs = %{
      type: :load,
      trigger: parent.trigger,
      protocol: requested_names(args, "protocols"),
      payload: requested_names(args, "payloads"),
      # Carry the parent's target snapshot so the row survives the target
      # filter (and stays attributable if the target is later deleted).
      config: Map.take(parent.config || %{}, ["target_snapshot"]),
      git_sha: parent.git_sha,
      git_branch: parent.git_branch,
      target_id: parent.target_id,
      schedule_id: parent.schedule_id,
      self_update_ran: parent.self_update_ran
    }

    case TestRun.create(attrs, actor: actor) do
      {:ok, run} ->
        log_ash_error(
          complete_run(
            run.id,
            %{
              status: :failed,
              finished_at: DateTime.utc_now(),
              raw_output: message,
              failure_summary: failure_summary
            },
            actor: actor
          ),
          "complete placeholder run #{run.id}"
        )

        broadcast_run_created(run.id)
        broadcast_run_completed(run.id)
        {:ok, run}

      {:error, error} ->
        Logger.error(
          "Observatory: failed to record visible failure for parent #{parent.id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # The requested (pre-resolution) names, joined for the placeholder row's
  # protocol/payload columns — resolution emptied the list, so the REQUESTED
  # names are the informative ones. "none" when nothing was requested at all.
  defp requested_names(args, key) do
    case Map.get(args, key) do
      list when is_list(list) and list != [] ->
        Enum.map_join(list, "+", &to_string/1)

      _ ->
        "none"
    end
  end

  defp run_load_test_protocol(protocol, payload, axes, load_test_opts, project_root, actor) do
    # Create a separate TestRun for this protocol/payload combination
    config = %{
      "warmup" => load_test_opts.warmup,
      "scenarios" => load_test_opts.scenarios,
      "methods" => load_test_opts.methods,
      "target_snapshot" => target_snapshot(load_test_opts.target),
      "parent_run_id" => Map.get(load_test_opts, :parent_run_id)
    }

    config =
      if load_test_opts.multiplier,
        do: Map.put(config, "multiplier", load_test_opts.multiplier),
        else: config

    # The table a large pipeline run took, so a run on the shared table
    # tells itself apart from one on a profile's own (and from runs before
    # the shared table, which have no such key).
    config =
      if axes && payload == "large",
        do: Map.put(config, "large_table", large_table(payload, axes, load_test_opts)),
        else: config

    git_info = run_git_info(project_root)

    case TestRun.create(
           %{
             type: :load,
             trigger: load_test_opts.trigger,
             protocol: protocol,
             payload: payload,
             # A pipeline run's axes are fields of their own, which the run
             # list filters on and Compare and the trends match on; nil for
             # a run without pipelines.
             door: axes && axes.door,
             pipeline_profile: axes && axes.profile,
             pipeline_mode: axes && axes.mode,
             config: config,
             git_sha: git_info.sha,
             git_branch: git_info.branch,
             target_id: load_test_opts.target.id,
             schedule_id: load_test_opts.schedule_id,
             self_update_ran: load_test_opts.self_update_ran
           },
           actor: actor
         ) do
      {:ok, run} ->
        broadcast_run_created(run.id)

        try do
          do_run_load_test_protocol(
            run,
            protocol,
            payload,
            axes,
            load_test_opts,
            project_root,
            actor
          )
        rescue
          e ->
            stacktrace = __STACKTRACE__

            Logger.error(
              "Observatory: load test crashed for #{protocol}/#{payload} run #{run.id}: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
            )

            log_ash_error(
              complete_run(
                run.id,
                %{
                  status: :error,
                  finished_at: DateTime.utc_now(),
                  raw_output:
                    "Crashed: #{Exception.message(e)}\n#{Exception.format_stacktrace(stacktrace)}"
                },
                actor: actor
              ),
              "mark crashed run #{run.id} as error"
            )

            broadcast_run_completed(run.id)
            :error
        end

      {:error, error} ->
        Logger.error(
          "Observatory: failed to create load test run for #{protocol}/#{payload}: #{inspect(error)}"
        )

        :error
    end
  end

  defp do_run_load_test_protocol(
         run,
         protocol,
         payload,
         axes,
         load_test_opts,
         project_root,
         actor
       ) do
    log_ash_error(TestRun.start(run.id, %{}, actor: actor), "start run #{run.id}")
    LiveOutput.start_run(run.id)
    broadcast_run_started(run.id)

    Logger.info(
      "Observatory: running load test for protocol #{protocol}/#{payload}, run #{run.id}"
    )

    args = load_test_args(protocol, payload, axes, load_test_opts)

    # Record time before running so we can reject stale JSON files from earlier runs
    test_started_at = System.os_time(:second)

    # TEST_API_KEY + LOAD_TEST_TENANT_ID come from the target via
    # build_runner_env (contract §B); a missing load key was already caught
    # by run_load_tests/3's prerequisite check.
    env =
      case build_runner_env(load_test_opts.target, :load) do
        {:ok, env} ->
          env

        {:error, reason} ->
          raise "Cannot build runner environment: #{health_failure_message(reason)}"
      end

    # Execute load test with streaming output
    {output, exit_code} =
      run_command_streaming(
        run.id,
        Path.join(project_root, "load_test/run_load_test.sh"),
        args: args,
        cd: project_root,
        env: env ++ [{"LOAD_TEST_RUN_ID", to_string(run.id)}],
        # Aborting the batch must kill the tier running right now.
        abort_run_ids: List.wrap(Map.get(load_test_opts, :parent_run_id))
      )

    # Parse metrics from JSON file (preferred) or fall back to raw output parsing
    parsed_metrics =
      load_parsed_metrics(
        run_label(protocol, axes, large_table(payload, axes, load_test_opts)),
        project_root,
        output,
        test_started_at
      )

    Logger.info(
      "Observatory: parsed #{length(parsed_metrics)} metrics from #{protocol} load test output"
    )

    persist_performance_metrics(parsed_metrics, run.id, actor)

    # Capture server-side telemetry snapshot AFTER this protocol's load test.
    # The caller snapshots metrics BEFORE starting, so we compute the delta
    # to get metrics for just this protocol run (not cumulative).
    server_metrics_after = PerformanceMetrics.get_metrics_summary()

    status = determine_load_test_status(exit_code, output, parsed_metrics)
    scenario_count = count_unique_scenarios(parsed_metrics)

    log_ash_error(
      complete_run(
        run.id,
        %{
          status: status,
          finished_at: DateTime.utc_now(),
          total_tests: scenario_count,
          passed_count: if(status == :passed, do: scenario_count, else: 0),
          failed_count: if(status != :passed, do: scenario_count, else: 0),
          raw_output: String.slice(output, 0, 500_000),
          server_metrics: server_metrics_after
        },
        actor: actor
      ),
      "complete protocol run #{run.id}"
    )

    broadcast_run_completed(run.id)

    if status == :passed, do: :ok, else: :error
  end

  # `load_test/run_load_test.sh` arguments from the run's configurable options;
  # each optional flag is passed only when it differs from the script default.
  defp load_test_args(protocol, payload, axes, load_test_opts) do
    [protocol, "-s", load_test_opts.scenarios, "-w", load_test_opts.warmup] ++
      if(load_test_opts.multiplier, do: ["-m", load_test_opts.multiplier], else: []) ++
      if(payload != "small", do: ["-P", payload], else: []) ++
      if(load_test_opts.methods != @default_methods,
        do: ["-M", Enum.join(load_test_opts.methods, ",")],
        else: []
      ) ++
      axes_args(axes) ++
      if(large_table(payload, axes, load_test_opts) == "stress",
        do: ["--large-table", "stress"],
        else: []
      ) ++
      if(load_test_opts.replicates, do: ["-r", load_test_opts.replicates], else: []) ++
      Enum.flat_map(load_test_opts.ceilings, fn {flag, value} -> [flag, value] end)
  end

  defp axes_args(nil), do: []

  defp axes_args(axes),
    do: ["--door", axes.door, "--pipeline-profile", axes.profile, "--mode", axes.mode]

  ## ── pipeline axes (spec 047) ───────────────────────────────────────────

  @doc """
  The pipeline axes of a load run's config: one entry per door × profile ×
  mode, or `[nil]` for a run that names none of `doors`,
  `pipeline_profiles` and `modes` (today's run). Profile `none` gets one
  mode, interpreted, since mode changes nothing without pipelines; unknown
  names (a typo, or a profile a later release renamed, in a saved schedule)
  are dropped with a warning. A guest profile named with `@port`, from
  before the port runtime became the default, is its plain name now
  (`Observatory.current_profile/1`), so it runs on the same runtime. Each
  entry carries the report label `pl-<profile>-<door>-<mode>-<protocol>`
  (`run_label/2`). Public for tests.
  """
  def pipeline_axes(args) do
    if Enum.any?(~w(doors pipeline_profiles modes), &Map.has_key?(args, &1)) do
      doors = names(args, "doors", Observatory.load_doors(), ["forward"])

      profiles =
        args
        |> Map.update("pipeline_profiles", nil, fn
          list when is_list(list) -> Enum.map(list, &Observatory.current_profile/1)
          other -> other
        end)
        |> names("pipeline_profiles", Observatory.pipeline_profiles(), ["none"])

      modes = names(args, "modes", Observatory.pipeline_modes(), ["interpreted"])

      for door <- doors,
          profile <- profiles,
          mode <- if(profile == "none", do: ["interpreted"], else: modes) do
        %{door: door, profile: profile, mode: mode}
      end
      |> Enum.uniq()
    else
      [nil]
    end
  end

  defp names(args, key, valid, default) do
    case Map.get(args, key) do
      list when is_list(list) and list != [] ->
        {kept, unknown} = Enum.split_with(list, &(&1 in valid))

        if unknown != [] do
          Logger.warning(
            "Observatory: unknown #{key} #{inspect(unknown)} dropped from a load run " <>
              "(known: #{Enum.join(valid, ", ")})" <>
              if(kept == [], do: "; running #{inspect(default)} instead", else: "")
          )
        end

        if kept == [], do: default, else: kept

      _absent ->
        default
    end
  end

  @doc """
  Whether a protocol runs on an axis from `pipeline_axes/1`. The reverse
  door takes http, https and http2 only (load_test.exs exits 2 on any
  other); those combinations are not run. Public so the Observatory's run
  button counts the child runs this worker will start.
  """
  def axis_fits?(%{door: "reverse"}, protocol),
    do: protocol in Observatory.reverse_door_protocols()

  def axis_fits?(_axis, _protocol), do: true

  @doc """
  A load run's label: its protocol, or `pl-<profile>-<door>-<mode>-<protocol>`
  with pipeline axes, the name `load_test.exs` gives its report, by which
  the worker finds the run's metrics. Public for tests.
  """
  def run_label(protocol, nil), do: protocol

  def run_label(protocol, axes),
    do:
      "pl-#{String.replace(axes.profile, [":", "@"], "_")}-#{axes.door}-#{axes.mode}-#{protocol}"

  @doc """
  `run_label/2` for a run on a large table: `load_test.exs` adds `-stress`
  before the protocol for a run on the profiles' own tables
  (`--large-table stress`). Public for tests.
  """
  def run_label(protocol, axes, "stress") when is_map(axes),
    do:
      "pl-#{String.replace(axes.profile, [":", "@"], "_")}-#{axes.door}-#{axes.mode}-stress-#{protocol}"

  def run_label(protocol, axes, _table), do: run_label(protocol, axes)

  # `large_table`: "stress" runs a pipeline run at -P large on each body
  # profile's own table (the audit's L cases), anything else on the shared
  # one every profile takes.
  defp large_table_from_args(args),
    do: if(Map.get(args, "large_table") == "stress", do: "stress", else: "shared")

  # The table a run takes: only a pipeline run at -P large has a choice.
  defp large_table(payload, axes, load_test_opts) when payload == "large" and is_map(axes),
    do: Map.get(load_test_opts, :large_table, "shared")

  defp large_table(_payload, _axes, _load_test_opts), do: nil

  # The flags `run_load_test.sh` takes for the sampler ceilings; anything
  # else in `ceilings` is ignored.
  @ceiling_flags %{
    "max_mem_growth_mb" => "--max-mem-growth-mb",
    "max_binary_growth_mb" => "--max-binary-growth-mb",
    "max_mailbox" => "--max-mailbox",
    "max_process_mb" => "--max-process-mb",
    "max_held_bytes_settled" => "--max-held-bytes-settled",
    "max_spool_files_settled" => "--max-spool-files-settled"
  }

  defp ceilings_from_args(args) do
    case Map.get(args, "ceilings") do
      %{} = ceilings ->
        for {key, value} <- ceilings,
            flag = Map.get(@ceiling_flags, to_string(key)),
            is_integer(value) and value >= 0,
            do: {flag, value}

      _none ->
        []
    end
  end

  defp replicates_from_args(args) do
    case Map.get(args, "replicates") do
      n when is_integer(n) and n > 1 -> n
      _one -> nil
    end
  end

  defp persist_performance_metrics(parsed_metrics, run_id, actor) do
    Enum.each(parsed_metrics, fn metric ->
      case PerformanceMetric.create(Map.merge(metric, %{test_run_id: run_id}), actor: actor) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("Failed to create performance metric: #{inspect(error)}")
      end
    end)
  end

  # Feature 033 retired the server-side per-protocol OVERHEAD metrics
  # (`server_h1_overhead_*` / `server_h2_overhead_*`). They were computed as
  # `total_request_h<n>` minus `request_http<n>`, and the subtrahend came from
  # the outbound `[:alternera, :pool, :request]` event whose emitter was
  # deleted with the Mint pools in feature 024 — so every one of them has
  # evaluated to `nil` and stored nothing since then. There is no outbound-call
  # timing event on the streaming path to rebuild them from, so rather than keep
  # a producer that can only ever produce nothing, the metric is retired.
  #
  # The Observatory's server-overhead chart is deliberately LEFT IN PLACE: it
  # reads persisted `PerformanceMetric` rows and still renders the historical
  # ones, and drops to an empty series on its own when there are none.
  #
  # The full server-side telemetry snapshot is still captured on the run itself
  # (`server_metrics`), now carrying the reworked metric set.

  defp load_parsed_metrics(protocol, project_root, raw_output, test_started_at) do
    reports_dir = Path.join([project_root, "load_test", "reports"])

    # Find the most recent JSON file for this protocol written AFTER the test started.
    # This prevents reading a stale file from a previous run (e.g. when the current
    # run fails before writing its own report).
    json_metrics =
      case File.ls(reports_dir) do
        {:ok, files} ->
          # Match: <protocol>_YYYYMMDD_HHMMSS.json (format must match load_test report output)
          # This prevents "http2" from matching "http2_http1_*.json"
          pattern = ~r/^#{Regex.escape(protocol)}_\d{8}_\d{6}\.json$/

          recent =
            files
            |> Enum.filter(&String.match?(&1, pattern))
            |> Enum.sort(:desc)
            |> Enum.take(1)

          case recent do
            [latest] ->
              path = Path.join(reports_dir, latest)

              case File.stat(path, time: :posix) do
                {:ok, %{mtime: mtime}} when mtime >= test_started_at ->
                  MetricsParser.parse_json_results(path)

                {:ok, %{mtime: mtime}} ->
                  Logger.warning(
                    "Observatory: ignoring stale JSON report for #{protocol} " <>
                      "(file mtime #{mtime} < test started #{test_started_at})"
                  )

                  []

                {:error, reason} ->
                  Logger.warning("Observatory: could not stat #{path}: #{inspect(reason)}")

                  []
              end

            [] ->
              []
          end

        {:error, reason} ->
          Logger.warning(
            "Observatory: could not list reports dir #{reports_dir}: #{inspect(reason)}"
          )

          []
      end

    if json_metrics != [] do
      Logger.info("Observatory: using JSON results file for #{protocol} metrics")
      json_metrics
    else
      Logger.info("Observatory: falling back to raw output parsing for #{protocol} metrics")
      MetricsParser.parse_raw_output(raw_output)
    end
  end

  defp broadcast_run_created(run_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      @pubsub_topic,
      {:run_created, run_id}
    )
  end

  defp broadcast_run_started(run_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      @pubsub_topic,
      {:run_started, run_id}
    )
  end

  defp broadcast_run_completed(run_id) do
    TestRun.broadcast_run_completed(run_id)
  end

  @doc """
  Classifies a finished load-test protocol run.

  A run is only `:passed` when the script exited cleanly AND the traffic it
  generated actually succeeded. `load_test.exs` prints
  "✗ FAILED — nominal pass rate below 100%" but still exits 0, so the exit code
  alone would mark a run where every request failed as passed.
  """
  def determine_load_test_status(exit_code, output, parsed_metrics) do
    failed_setup =
      String.contains?(output, "Failed to enable metrics") or
        String.contains?(output, "Test mode not enabled")

    nominal_rate = nominal_pass_rate(parsed_metrics)

    cond do
      exit_code != 0 ->
        :failed

      failed_setup ->
        :error

      nominal_rate != nil and nominal_rate < 100.0 ->
        Logger.warning(
          "Observatory: load run marked failed — nominal pass rate #{nominal_rate}% (< 100%)"
        )

        :failed

      true ->
        :passed
    end
  end

  # Minimum proxy-side success rate across the non-overload scenarios, or nil
  # when the run produced no proxy success-rate metrics (e.g. proxy unavailable,
  # overload-only scenario selection). Mirrors `print_pass_rate_summary/1` in
  # load_test/load_test.exs and the Nom%/OL% split shown in the Observatory UI.
  defp nominal_pass_rate(parsed_metrics) do
    parsed_metrics
    |> Enum.filter(fn metric ->
      metric.metric_name == "success_rate" and
        metric.scenario_number < @overload_scenario_threshold
    end)
    |> Enum.map(& &1.value)
    |> case do
      [] -> nil
      rates -> Enum.min(rates)
    end
  end

  defp count_unique_scenarios(parsed_metrics) do
    parsed_metrics
    |> Enum.map(& &1.scenario_number)
    |> Enum.uniq()
    |> length()
  end

  defp build_failure_summary(file_results) do
    failed_files =
      file_results
      |> Enum.filter(&(&1.status == :fail))
      |> Enum.map(fn %{file: file} ->
        file |> Path.basename() |> String.replace_suffix(".exs", "")
      end)

    case failed_files do
      [] ->
        nil

      files when length(files) <= 3 ->
        "#{length(files)} failed: #{Enum.join(files, ", ")}"

      files ->
        shown = Enum.take(files, 3)
        remaining = length(files) - 3
        "#{length(files)} failed: #{Enum.join(shown, ", ")} ... and #{remaining} more"
    end
  end

  @doc false
  # Every completion goes through here. A run whose completion write fails
  # would otherwise stay :running for good — and `PullWorker` refuses to start
  # anything while one is :running, so one dead row blocked every later run
  # until StuckRunCleanupWorker's 130-minute timeout. On failure the run is
  # closed as :error with the reason and nothing else, the fields least likely
  # to be what the database refused. Public for tests.
  def complete_run(run_id, params, opts) do
    case TestRun.complete(run_id, params, opts) do
      {:ok, run} ->
        {:ok, run}

      {:error, error} ->
        Logger.error(
          "Observatory: failed to record the result of run #{run_id}, closing it as error: " <>
            inspect(error)
        )

        run_id
        |> TestRun.complete(
          %{
            status: :error,
            finished_at: Map.get(params, :finished_at) || DateTime.utc_now(),
            failure_summary:
              "Could not record the run's result: " <>
                String.slice(Exception.message(Ash.Error.to_error_class(error)), 0, 200)
          },
          opts
        )
        |> log_fallback_failure(run_id)
    end
  end

  # The run is now stranded at :running until StuckRunCleanupWorker's
  # timeout, and nothing else will say so.
  defp log_fallback_failure({:ok, run}, _run_id), do: {:ok, run}

  defp log_fallback_failure({:error, error}, run_id) do
    Logger.error(
      "Observatory: could not close run #{run_id} as error either; it stays :running " <>
        "until StuckRunCleanupWorker fails it: #{inspect(error)}"
    )

    {:error, error}
  end

  defp log_ash_error({:ok, result}, _context), do: {:ok, result}

  defp log_ash_error({:error, error}, context) do
    Logger.error("Observatory: failed to #{context}: #{inspect(error)}")
    {:error, error}
  end

  # The tenant used by load tests on the target instance (027) — a plain
  # attribute on the target, NOT a lookup in the local DB (the tenant may
  # live on a remote instance).
  defp load_tenant_id(%Target{load_tenant_id: id}) when is_binary(id), do: {:ok, id}

  defp load_tenant_id(%Target{} = target) do
    Logger.error("Observatory: target #{target.name} has no load-test tenant configured")
    {:error, :load_test_tenant_not_configured}
  end

  @doc """
  Lists available system test files (system_test/*_test.exs) from the runner
  bundle. Used for both UI display and path traversal validation.
  """
  def list_system_test_files do
    dir = Path.join(Observatory.runner_root(), "system_test")

    case File.ls(dir) do
      {:ok, files} ->
        files
        |> Enum.filter(&String.ends_with?(&1, "_test.exs"))
        |> Enum.map(fn f -> "system_test/#{f}" end)

      {:error, _} ->
        []
    end
  end

  # Git identity for sub-run rows. A release has no git binary — the runner
  # manifest carries the SHA/branch baked at image build.
  defp run_git_info(project_root) do
    case Observatory.runner_manifest() do
      %{} = manifest ->
        %{
          sha: Map.get(manifest, "git_sha", "unknown"),
          branch: Map.get(manifest, "git_branch", "unknown")
        }

      nil ->
        %{
          sha: git_cmd(["rev-parse", "HEAD"], project_root),
          branch: git_cmd(["rev-parse", "--abbrev-ref", "HEAD"], project_root)
        }
    end
  end

  defp git_cmd(args, project_root) do
    case System.cmd("git", args, cd: project_root, stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> "unknown"
    end
  rescue
    # No git binary at all (slim container without a manifest)
    e in ErlangError ->
      Logger.warning("Observatory: git unavailable: #{inspect(e)}")
      "unknown"
  end

  # Configuration via system environment variables. Scheduling is not among
  # them: schedules are `Observatory.Schedule` rows.
  #
  # Load test options (runtime):
  #   OBSERVATORY_PROTOCOLS:     comma-separated list of protocols (default: Observatory.default_protocols/0)
  #   OBSERVATORY_SCENARIOS:     comma-separated scenario numbers  (default: "1,2,3,4")
  #   OBSERVATORY_WARMUP_ROUNDS: warmup rounds before measuring    (default: "1")
  #   OBSERVATORY_METHODS:       comma-separated HTTP methods       (default: "get")
  #   LOAD_TEST_MULTIPLIER:      request count multiplier           (default: none)
  defp protocols_from_args(args) do
    case Map.get(args, "protocols") do
      protocols when is_list(protocols) and protocols != [] ->
        Enum.filter(protocols, &(&1 in Observatory.protocols()))

      _ ->
        configured_protocols()
    end
  end

  defp payloads_from_args(args) do
    case Map.get(args, "payloads") do
      payloads when is_list(payloads) and payloads != [] ->
        Enum.filter(payloads, &(&1 in @valid_payloads))

      _ ->
        configured_payload()
    end
  end

  # An empty list after filtering (every requested method unknown) falls back
  # to the default rather than running nothing: the script does the same.
  defp methods_from_args(args) do
    methods =
      case Map.get(args, "methods") do
        methods when is_list(methods) and methods != [] ->
          Enum.filter(@valid_methods, &(&1 in methods))

        _ ->
          configured_methods()
      end

    if methods == [], do: @default_methods, else: methods
  end

  defp configured_methods do
    case System.get_env("OBSERVATORY_METHODS") do
      nil ->
        @default_methods

      "" ->
        @default_methods

      methods ->
        requested =
          methods
          |> String.split(",", trim: true)
          |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

        Enum.filter(@valid_methods, &(&1 in requested))
    end
  end

  defp configured_protocols do
    case System.get_env("OBSERVATORY_PROTOCOLS") do
      nil ->
        Observatory.default_protocols()

      "" ->
        Observatory.default_protocols()

      protocols ->
        protocols
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&(&1 in Observatory.protocols()))
    end
  end

  defp configured_scenarios do
    case System.get_env("OBSERVATORY_SCENARIOS") do
      nil -> @default_scenarios
      "" -> @default_scenarios
      scenarios -> scenarios
    end
  end

  defp configured_warmup_rounds do
    case System.get_env("OBSERVATORY_WARMUP_ROUNDS") do
      nil -> @default_warmup_rounds
      "" -> @default_warmup_rounds
      rounds -> rounds
    end
  end

  # A job's multiplier goes to the script as `-m`, which expands it
  # unquoted: one that is not a plain number (a schedule's, a job inserted
  # by hand, the environment's) is dropped, logged, and the run goes on
  # without one, never with extra options (`LoadMultiplier`).
  defp checked_multiplier(nil, _run_id), do: nil

  defp checked_multiplier(multiplier, run_id) do
    case LoadMultiplier.parse(multiplier) do
      {:ok, multiplier} ->
        multiplier

      :error ->
        Logger.error(
          "Observatory: load run #{run_id} multiplier #{inspect(multiplier)} refused, " <>
            "not a number from #{LoadMultiplier.range()}; running without one"
        )

        nil
    end
  end

  defp configured_multiplier do
    case System.get_env("LOAD_TEST_MULTIPLIER") do
      nil -> @default_multiplier
      "" -> @default_multiplier
      multiplier -> multiplier
    end
  end

  defp configured_payload do
    case System.get_env("OBSERVATORY_PAYLOAD") do
      nil ->
        @default_payloads

      "" ->
        @default_payloads

      payloads ->
        payloads
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&(&1 in @valid_payloads))
    end
  end

  # Streaming command execution via Port.open
  # Output arrives incrementally and is broadcast via LiveOutput for real-time UI updates.

  # Erlang-runtime env vars exported by erlexec into THIS BEAM's environment
  # and inherited by spawned ports. The runner scripts start their OWN
  # elixir/erl (the bundle toolchain); with these inherited from a release,
  # erlexec resolves the RELEASE's root and dies with
  # {'cannot get bootfile','/app/bin/start.boot'}. Also scrub RELEASE_* so
  # the runner's mix/elixir never mistake themselves for a release. Same
  # scrubbing is harmless in dev (scripts find erl via PATH).
  @scrubbed_env_vars ~w(ROOTDIR BINDIR EMU PROGNAME ELIXIR_ERL_OPTIONS
                        RELEASE_ROOT RELEASE_NAME RELEASE_VSN RELEASE_COOKIE
                        RELEASE_NODE RELEASE_COMMAND RELEASE_MODE
                        RELEASE_DISTRIBUTION RELEASE_BOOT_SCRIPT
                        RELEASE_BOOT_SCRIPT_CLEAN RELEASE_SYS_CONFIG
                        RELEASE_VM_ARGS RELEASE_REMOTE_VM_ARGS)

  @doc false
  # Public for tests: converts the env pairs to Port charlist form and
  # prepends unset entries ({var, false}) for the scrubbed variables, plus a
  # cleaned PATH when the inherited one is release-polluted.
  def sanitized_port_env(env) do
    unsets = Enum.map(@scrubbed_env_vars, fn var -> {String.to_charlist(var), false} end)

    {erl_aflags, env} = Enum.split_with(env, fn {k, _v} -> k == "ERL_AFLAGS" end)

    sets =
      Enum.map(env, fn {k, v} ->
        {String.to_charlist(k), String.to_charlist(v)}
      end)

    unsets ++ path_override() ++ sets ++ [unicode_stdio_flags(erl_aflags)]
  end

  # A BEAM picks its standard-output encoding from the locale, and under a
  # port with no LANG/LC_* it picks latin1: the load runner's spread lines
  # (`51783.0 ± 397.8 (CV 0.8%)`, `987.0 ± 162.1 µs`) then reach us as the
  # lone bytes 0xB1 and 0xB5, which are not UTF-8 and which Postgres refuses
  # in `raw_output`. `standard_io_encoding` pins every runner BEAM to UTF-8
  # whatever locale the host has (or lacks). Appended to the run's own
  # ERL_AFLAGS, else to the inherited one, rather than replacing it, and
  # placed last so no other entry can override it.
  @unicode_stdio_flag "-kernel standard_io_encoding unicode"

  defp unicode_stdio_flags(run_erl_aflags) do
    base =
      case List.last(run_erl_aflags) do
        {_key, value} -> value
        nil -> System.get_env("ERL_AFLAGS")
      end

    flags =
      case base do
        nil -> @unicode_stdio_flag
        "" -> @unicode_stdio_flag
        inherited -> inherited <> " " <> @unicode_stdio_flag
      end

    {~c"ERL_AFLAGS", String.to_charlist(flags)}
  end

  # erlexec PREPENDS the release's erts bin dir (and mix release adds
  # RELEASE_ROOT/bin) to PATH; the bundle's `elixir` wrapper execs plain
  # `erl` from PATH, which then resolves the RELEASE's ROOTDIR and dies with
  # {'cannot get bootfile','/app/bin/start.boot'}. Strip every PATH segment
  # belonging to the release (or the parent BEAM's BINDIR) so spawned
  # scripts find the toolchain's erl/elixir instead. No-op when nothing
  # matches (dev checkout under a normal PATH).
  defp path_override do
    case System.get_env("PATH") do
      nil ->
        []

      path ->
        bindir = System.get_env("BINDIR")
        release_root = System.get_env("RELEASE_ROOT")

        segments = String.split(path, ":")

        cleaned =
          Enum.reject(segments, fn segment ->
            segment == bindir or
              (is_binary(release_root) and release_root != "" and
                 String.starts_with?(segment, release_root <> "/"))
          end)

        if cleaned == segments do
          []
        else
          [{~c"PATH", String.to_charlist(Enum.join(cleaned, ":"))}]
        end
    end
  end

  defp run_command_streaming(run_id, executable, opts) do
    # An operator abort arrives as a message in THIS process's mailbox, which
    # is where the output loop below is already blocked. Subscribing here
    # rather than at job start keeps the window to exactly the period a
    # killable process exists.
    #
    # `:abort_run_ids` carries the BATCH parent: aborting a load batch has to
    # kill the tier running right now, not wait politely for it to finish —
    # the parent and the child are different runs, and the process streaming
    # the child must hear about both.
    abort_run_ids = [run_id | Keyword.get(opts, :abort_run_ids, [])]
    Enum.each(abort_run_ids, &Phoenix.PubSub.subscribe(Alternera.PubSub, RunAbort.topic(&1)))

    cd = Keyword.get(opts, :cd, File.cwd!())
    args = Keyword.get(opts, :args, [])
    env = Keyword.get(opts, :env, [])

    port_env = sanitized_port_env(env)

    # Use setsid (util-linux) to start the process in a session and process
    # group of its own, so kill_port_process can signal the whole tree as one
    # group. Without a setsid binary (macOS) the command runs directly; ERTS
    # still gives the port's process a group of its own, and should a child
    # ever land in the BEAM's group, ProcessTree.kill_targets/2 names it and
    # every descendant explicitly instead — the kill lands either way.
    try do
      case System.find_executable("setsid") do
        nil ->
          Logger.info(
            "Observatory: setsid not found in PATH, running the runner without a session " <>
              "of its own; aborts signal its process tree directly"
          )

          run_command_with_port(run_id, nil, executable, args, cd, port_env)

        setsid ->
          run_command_with_port(run_id, setsid, executable, args, cd, port_env)
      end
    after
      # A batch streams one run after another in this same process; a stale
      # abort message must not reach the next one.
      unsubscribe_abort(abort_run_ids)
    end
  end

  defp unsubscribe_abort(run_ids) do
    Enum.each(run_ids, &Phoenix.PubSub.unsubscribe(Alternera.PubSub, RunAbort.topic(&1)))
  end

  defp run_command_with_port(run_id, setsid, executable, args, cd, port_env) do
    {spawn_executable, spawn_args} =
      if setsid do
        # --wait: parent waits for child and propagates its exit code.
        # Without --wait, setsid forks (child is a process group leader), the
        # parent exits immediately with 0, and the Port gets the wrong exit code.
        {to_charlist(setsid),
         [~c"--wait", to_charlist(executable) | Enum.map(args, &to_charlist/1)]}
      else
        {to_charlist(executable), Enum.map(args, &to_charlist/1)}
      end

    port =
      Port.open({:spawn_executable, spawn_executable}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, spawn_args},
        {:cd, to_charlist(cd)},
        {:env, port_env}
      ])

    collect_port_output(run_id, port, [])
  after
    LiveOutput.finish_run(run_id)
  end

  # 120 minutes: the system suite runs about 80 minutes at 3,000 tests
  # (2026-10), and this kills the process tree before StuckRunCleanupWorker
  # fails the row at 130. Prevents indefinite blocking.
  @port_timeout_ms 120 * 60 * 1_000
  # Cap in-process accumulator at 2 MB to match LiveOutput's @max_ets_bytes
  # (the system suite's log is about 1.1 MB at 3,000 tests, 2026-10).
  @max_acc_bytes 2_000_000
  # Sentinel pattern emitted by run_load_test.sh / run_system_test.sh as the
  # last line before `exit`.  On macOS, BEAM helper processes (inet_gethost,
  # erl_child_setup) can keep the Port pipe's write-end open after the main
  # shell exits, so {:exit_status} never arrives.  Detecting the sentinel lets
  # us return immediately without waiting for the pipe to close.
  @exit_code_sentinel ~r/LOAD_TEST_EXIT_CODE:(\d+)/
  # Keep enough bytes from the previous chunk to handle the sentinel being
  # split across two TCP deliveries (sentinel is ~22 bytes).
  @sentinel_overlap 50

  defp collect_port_output(run_id, port, acc, acc_size \\ 0, prev_tail \\ "") do
    receive do
      {^port, {:data, chunk}} ->
        LiveOutput.append_output(run_id, chunk)

        # Match against prev_tail <> chunk so a sentinel split across two
        # consecutive chunks is still detected.
        match_buf = prev_tail <> chunk

        case Regex.run(@exit_code_sentinel, match_buf) do
          [_, code_str] ->
            Logger.info(
              "Observatory: detected exit sentinel (code #{code_str}) for run #{run_id}, closing port"
            )

            kill_port_process(port)
            output = [chunk | acc] |> Enum.reverse() |> IO.iodata_to_binary()
            {output, String.to_integer(code_str)}

          nil ->
            new_tail =
              binary_slice(chunk, max(byte_size(chunk) - @sentinel_overlap, 0), @sentinel_overlap)

            new_size = acc_size + byte_size(chunk)

            if new_size <= @max_acc_bytes do
              collect_port_output(run_id, port, [chunk | acc], new_size, new_tail)
            else
              # Soft cap: stop growing the in-process accumulator but keep streaming
              # to LiveOutput ETS. Pass @max_acc_bytes so no future chunks sneak in.
              truncation_marker = "\n\n[OUTPUT TRUNCATED at #{div(@max_acc_bytes, 1000)}KB]\n"

              collect_port_output(
                run_id,
                port,
                [truncation_marker | acc],
                @max_acc_bytes,
                new_tail
              )
            end
        end

      {^port, {:exit_status, status}} ->
        # Port is auto-closed by the Erlang runtime after delivering {:exit_status},
        # so calling Port.close here would raise ArgumentError.
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:abort_run, _aborted_run_id} ->
        # The row is already marked :cancelled by RunAbort, and TestRun's
        # :complete action will not relabel it — so this only has to stop the
        # process tree and unwind. @aborted_exit_status is what tells the
        # caller not to treat a half-finished report as a verdict.
        Logger.warning(
          "Observatory TestWorker: run #{run_id} aborted by operator, killing process"
        )

        kill_port_process(port)
        output = acc |> Enum.reverse() |> IO.iodata_to_binary()
        {output <> "\n[ABORTED by operator]\n", @aborted_exit_status}

      other ->
        Logger.debug(
          "Observatory TestWorker: draining unexpected message in port receive for run #{run_id}: #{inspect(other)}"
        )

        collect_port_output(run_id, port, acc, acc_size, prev_tail)
    after
      @port_timeout_ms ->
        Logger.error(
          "Observatory TestWorker: port timed out after #{@port_timeout_ms}ms for run #{run_id}, killing process"
        )

        kill_port_process(port)
        output = acc |> Enum.reverse() |> IO.iodata_to_binary()

        {output <>
           "\n[TIMEOUT: test script did not complete within #{div(@port_timeout_ms, 60_000)} minutes]",
         1}
    end
  end

  # ⚠️ Two bugs lived here, and together they meant a run was NEVER killed —
  # not on abort, not on the exit sentinel, not on the port timeout (`@port_timeout_ms`). The
  # runner kept going, and its traffic with it.
  #
  # 1. `System.cmd("kill", ...)` needs a `kill` BINARY. Slim images (ours
  #    included) ship `kill` only as a shell builtin, so every call failed
  #    with :enoent — 63 times in one day's log — and the code logged a
  #    warning and carried on. Signals now go through `/bin/sh`, which has the
  #    builtin.
  # 2. The port's own pid is setsid's WAITER, not the runner: `setsid --wait`
  #    forks, and the child gets a session and process group of its own.
  #    Signalling the waiter's pid left the runner alive. `ProcessTree` reads
  #    the real groups from the OS (/proc on Linux, ps and pgrep elsewhere),
  #    and never returns our own (signalling that would kill the application):
  #    a child in our group is named explicitly with its descendants instead.
  # `kill` through /bin/sh: the builtin is there even when the binary is not.
  # Failures are logged rather than raised — a process that has already exited
  # is not an error — but they are LOGGED, because silence here is what let
  # the previous defect hide.
  # No empty-list clause: kill_targets/2 always returns at least the port's
  # own pid, and the compiler says so.
  defp signal_targets(signal, targets, os_pid) do
    args = Enum.map_join(targets, " ", &Integer.to_string/1)

    case System.cmd("/bin/sh", ["-c", "kill -#{signal} #{args}"], stderr_to_stdout: true) do
      {_output, 0} ->
        Logger.info("Observatory: sent SIG#{signal} to #{args} for port process #{os_pid}")

      {output, code} ->
        # Exit 1 with "no such process" is the normal race: it already died.
        Logger.info(
          "Observatory: SIG#{signal} to #{args} for port process #{os_pid} " <>
            "returned #{code}: #{String.trim(output)}"
        )
    end
  rescue
    e ->
      Logger.error(
        "Observatory: could not signal #{inspect(targets)} for port process " <>
          "#{os_pid}: #{Exception.message(e)}"
      )
  end

  @doc false
  # Public so the kill can be tested against a REAL setsid child: this is the
  # code path whose silent failure let aborted runs keep generating traffic.
  def kill_port_process(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} ->
        targets = ProcessTree.kill_targets(os_pid)
        signal_targets("TERM", targets, os_pid)

        # Fire-and-forget: SIGKILL after a grace period, so a runner that
        # ignores TERM still dies without blocking the Oban worker.
        Task.start(fn ->
          Process.sleep(@kill_grace_ms)
          signal_targets("KILL", targets, os_pid)
        end)

      nil ->
        :ok
    end

    try do
      if Port.info(port) != nil, do: Port.close(port)
    rescue
      e -> Logger.debug("Port close during cleanup failed: #{Exception.message(e)}")
    end
  end
end
