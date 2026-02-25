defmodule ReactiveProxy.Observatory.TestWorker do
  @moduledoc """
  Oban worker that waits for health, then runs system or load tests and stores results.

  ## Environment Variables

  Scheduling (compile-time, configured in `config.exs`):

    * `OBSERVATORY_SYSTEM_CRON` - cron schedule for system tests (default: `"0 * * * *"`)
    * `OBSERVATORY_LOAD_CRON` - cron schedule for load tests (default: `"0 2 * * *"`)

  Load test options (runtime):

    * `OBSERVATORY_PROTOCOLS` - comma-separated protocols (default: all 10)
    * `OBSERVATORY_PAYLOAD` - comma-separated payload sizes: small, medium, large (default: `"small"`)
    * `OBSERVATORY_SCENARIOS` - comma-separated scenario numbers (default: `"1,2,3,4"`)
    * `OBSERVATORY_WARMUP_ROUNDS` - warmup rounds before measuring (default: `"1"`)
    * `LOAD_TEST_MULTIPLIER` - request count multiplier (default: none)
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Ash.Query
  require Logger

  alias ReactiveProxy.Observatory.MetricsParser
  alias ReactiveProxy.Observatory.OutputParser
  alias ReactiveProxy.Observatory.PerformanceMetric
  alias ReactiveProxy.Observatory.TestResult
  alias ReactiveProxy.Observatory.TestRun
  alias ReactiveProxy.Telemetry.PerformanceMetrics

  @health_poll_interval_ms 2_000
  @health_timeout_ms 60_000
  @pubsub_topic "observatory:runs"

  @default_protocols ~w(http https http2 http1_http2 http2_http1 https1_https2 https2_https1 websocket http_passthrough https_passthrough)
  @default_payloads ["small"]
  @valid_payloads ~w(small medium large)
  @default_scenarios "1,2,3,4"
  @default_warmup_rounds "1"
  @default_multiplier nil

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run_id = Map.fetch!(args, "run_id")
    test_type = Map.get(args, "test_type", "system")

    case wait_for_health() do
      :ok ->
        case test_type do
          "system" ->
            run_system_tests(run_id)

          "load" ->
            run_load_tests(run_id, args)

          other ->
            Logger.error(
              "Observatory TestWorker: unknown test type #{inspect(other)} for run #{run_id}"
            )

            handle_health_failure(run_id, {:unknown_test_type, other})
        end

      {:error, reason} ->
        handle_health_failure(run_id, reason)
    end
  end

  # Health check polling
  defp wait_for_health do
    case read_api_key() do
      {:ok, api_key} ->
        health_url = health_url()
        deadline = System.monotonic_time(:millisecond) + @health_timeout_ms
        do_health_poll(health_url, api_key, deadline)

      {:error, reason} ->
        Logger.error(
          "Observatory: cannot perform health check, API key unavailable: #{inspect(reason)}"
        )

        {:error, {:missing_api_key, reason}}
    end
  end

  defp do_health_poll(url, api_key, deadline) do
    if System.monotonic_time(:millisecond) > deadline do
      {:error, :health_timeout}
    else
      case Req.get(url,
             headers: [{"authorization", "Bearer #{api_key}"}],
             receive_timeout: 5_000,
             connect_options: [timeout: 5_000]
           ) do
        {:ok, %{status: 200}} ->
          :ok

        _ ->
          Process.sleep(@health_poll_interval_ms)
          do_health_poll(url, api_key, deadline)
      end
    end
  end

  defp health_url do
    "#{phoenix_base_url()}/api/system/health"
  end

  defp phoenix_base_url do
    phoenix_host = Application.get_env(:reactive_proxy, :observatory_phoenix_host, "localhost")
    phoenix_port = Application.get_env(:reactive_proxy, :observatory_phoenix_port, 4000)
    "http://#{phoenix_host}:#{phoenix_port}"
  end

  defp handle_health_failure(run_id, reason) do
    message = health_failure_message(reason)
    Logger.error("Observatory TestWorker: #{message} for run #{run_id}")

    log_ash_error(
      TestRun.complete(
        run_id,
        %{
          status: :error,
          finished_at: DateTime.utc_now(),
          raw_output: message
        },
        actor: ReactiveProxy.SystemActor.new()
      ),
      "complete run #{run_id} (health failure)"
    )

    {:error, reason}
  end

  defp health_failure_message(:health_timeout),
    do: "Health check timed out after #{@health_timeout_ms}ms"

  defp health_failure_message({:missing_api_key, detail}),
    do: "API key unavailable: #{inspect(detail)}"

  defp health_failure_message(reason),
    do: "Health check failed: #{inspect(reason)}"

  # System test execution
  defp run_system_tests(run_id) do
    actor = ReactiveProxy.SystemActor.new()
    project_root = File.cwd!()

    Logger.info("Observatory TestWorker: starting system tests for run #{run_id}")

    # Mark run as running
    log_ash_error(TestRun.start(run_id, %{}, actor: actor), "start run #{run_id}")

    # Execute system tests
    {output, exit_code} =
      System.cmd(Path.join(project_root, "system_test/run_system_test.sh"), [],
        cd: project_root,
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "dev"}]
      )

    # Parse output
    {status, counts} =
      case OutputParser.parse_system_test_output(output) do
        {:ok, parsed} ->
          # Create TestResult records for each file
          create_file_results(run_id, parsed.file_results, actor)

          status = if parsed.failed == 0 and exit_code == 0, do: :passed, else: :failed
          {status, parsed}

        {:error, :parse_failed} ->
          Logger.warning("Observatory: failed to parse system test output for run #{run_id}")
          status = if exit_code == 0, do: :passed, else: :failed
          {status, %{total: 0, passed: 0, failed: 0, skipped: 0}}
      end

    # Complete the run
    log_ash_error(
      TestRun.complete(
        run_id,
        %{
          status: status,
          finished_at: DateTime.utc_now(),
          total_tests: counts.total,
          passed_count: counts.passed,
          failed_count: counts.failed,
          skipped_count: counts.skipped,
          raw_output: String.slice(output, 0, 500_000)
        },
        actor: actor
      ),
      "complete run #{run_id}"
    )

    # Broadcast completion
    broadcast_run_completed(run_id)

    :ok
  end

  defp create_file_results(run_id, file_results, actor) do
    Enum.each(file_results, fn %{file: file, status: status} ->
      case TestResult.create(
             %{
               test_run_id: run_id,
               test_file: file,
               status: status
             },
             actor: actor
           ) do
        {:ok, _} -> :ok
        {:error, error} -> Logger.error("Failed to create test result: #{inspect(error)}")
      end
    end)
  end

  # Load test execution (US-012)
  defp run_load_tests(run_id, args) do
    actor = ReactiveProxy.SystemActor.new()
    project_root = File.cwd!()

    Logger.info("Observatory TestWorker: starting load tests for run #{run_id}")

    # Validate prerequisites before starting any load tests
    with {:ok, tenant_id} <- load_test_tenant_id(),
         {:ok, api_key} <- read_load_test_api_key() do
      do_run_load_tests(run_id, tenant_id, api_key, project_root, actor, args)
    else
      {:error, reason} ->
        Logger.error("Observatory: load test prerequisites not met: #{inspect(reason)}")

        log_ash_error(
          TestRun.complete(
            run_id,
            %{
              status: :error,
              finished_at: DateTime.utc_now(),
              raw_output: "Load test prerequisites not met: #{inspect(reason)}"
            },
            actor: actor
          ),
          "complete run #{run_id} (prerequisites)"
        )

        broadcast_run_completed(run_id)
        :ok
    end
  end

  defp do_run_load_tests(run_id, tenant_id, api_key, project_root, actor, args) do
    protocols = protocols_from_args(args)
    payloads = payloads_from_args(args)

    # Inherit trigger from parent run so sub-runs reflect the actual trigger source
    parent_trigger =
      case Ash.get(TestRun, run_id, actor: actor) do
        {:ok, run} -> run.trigger
        _ -> :manual
      end

    scenarios = Map.get(args, "scenarios") || configured_scenarios()
    warmup = Map.get(args, "warmup") || configured_warmup_rounds()
    multiplier = Map.get(args, "multiplier") || configured_multiplier()

    load_test_opts = %{
      scenarios: scenarios,
      warmup: warmup,
      multiplier: multiplier,
      trigger: parent_trigger,
      tenant_id: tenant_id,
      api_key: api_key
    }

    results =
      for protocol <- protocols, payload <- payloads do
        # Reset server metrics before each run so the after-snapshot
        # contains only this run's data (not cumulative from prior runs)
        PerformanceMetrics.reset()
        run_load_test_protocol(protocol, payload, load_test_opts, project_root, actor)
      end

    # Determine parent status from sub-run outcomes
    all_ok = Enum.all?(results, &(&1 == :ok))
    parent_status = if all_ok, do: :passed, else: :failed

    # Complete the original run reflecting aggregate outcome
    log_ash_error(
      TestRun.complete(
        run_id,
        %{
          status: parent_status,
          finished_at: DateTime.utc_now(),
          raw_output:
            "Load tests completed for protocols: #{Enum.join(protocols, ", ")}, payloads: #{Enum.join(payloads, ", ")}"
        },
        actor: actor
      ),
      "complete parent load run #{run_id}"
    )

    broadcast_run_completed(run_id)

    :ok
  end

  defp run_load_test_protocol(protocol, payload, load_test_opts, project_root, actor) do
    # Create a separate TestRun for this protocol/payload combination
    config = %{
      "warmup" => load_test_opts.warmup,
      "scenarios" => load_test_opts.scenarios
    }

    config =
      if load_test_opts.multiplier,
        do: Map.put(config, "multiplier", load_test_opts.multiplier),
        else: config

    case TestRun.create(
           %{
             type: :load,
             trigger: load_test_opts.trigger,
             protocol: protocol,
             payload: payload,
             config: config,
             git_sha: get_current_sha(project_root),
             git_branch: get_current_branch(project_root)
           },
           actor: actor
         ) do
      {:ok, run} ->
        do_run_load_test_protocol(run, protocol, payload, load_test_opts, project_root, actor)

      {:error, error} ->
        Logger.error(
          "Observatory: failed to create load test run for #{protocol}/#{payload}: #{inspect(error)}"
        )

        :error
    end
  end

  defp do_run_load_test_protocol(run, protocol, payload, load_test_opts, project_root, actor) do
    log_ash_error(TestRun.start(run.id, %{}, actor: actor), "start run #{run.id}")
    broadcast_run_created(run.id)

    Logger.info(
      "Observatory: running load test for protocol #{protocol}/#{payload}, run #{run.id}"
    )

    # Build command args from configurable options
    args =
      [protocol, "-s", load_test_opts.scenarios, "-w", load_test_opts.warmup] ++
        if(load_test_opts.multiplier, do: ["-m", load_test_opts.multiplier], else: []) ++
        if(payload != "small", do: ["-P", payload], else: [])

    # Execute load test
    {output, exit_code} =
      System.cmd(
        Path.join(project_root, "load_test/run_load_test.sh"),
        args,
        cd: project_root,
        stderr_to_stdout: true,
        env: [
          {"TEST_API_KEY", load_test_opts.api_key},
          {"LOAD_TEST_TENANT_ID", load_test_opts.tenant_id}
        ]
      )

    # Parse metrics from JSON file (preferred) or fall back to raw output parsing
    parsed_metrics = load_parsed_metrics(protocol, project_root, output)

    Logger.info(
      "Observatory: parsed #{length(parsed_metrics)} metrics from #{protocol} load test output"
    )

    Enum.each(parsed_metrics, fn metric ->
      case PerformanceMetric.create(
             Map.merge(metric, %{test_run_id: run.id}),
             actor: actor
           ) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("Failed to create performance metric: #{inspect(error)}")
      end
    end)

    # Capture server-side telemetry snapshot AFTER this protocol's load test.
    # The caller snapshots metrics BEFORE starting, so we compute the delta
    # to get metrics for just this protocol run (not cumulative).
    server_metrics_after = PerformanceMetrics.get_metrics_summary()

    # Store per-protocol server-side overhead as PerformanceMetric records
    # Uses the after-snapshot (best available for this protocol run)
    store_server_protocol_overhead(run.id, server_metrics_after, actor)

    status = determine_load_test_status(exit_code, output)
    scenario_count = count_unique_scenarios(parsed_metrics)

    log_ash_error(
      TestRun.complete(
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

  defp store_server_protocol_overhead(_run_id, nil, _actor), do: :ok

  defp store_server_protocol_overhead(run_id, server_metrics, actor) do
    timing = server_metrics["timing"] || %{}
    h1_total = timing["total_request_h1"]
    h2_total = timing["total_request_h2"]
    h1_outbound = timing["request_http1"]
    h2_outbound = timing["request_http2"]

    metrics =
      [
        if(h1_total && h1_outbound,
          do: %{
            metric_name: "server_h1_overhead_avg",
            scenario_number: 0,
            scenario_name: "Server Telemetry",
            value: max((h1_total["avg"] || 0) - (h1_outbound["avg"] || 0), 0) / 1000,
            unit: "ms",
            test_run_id: run_id
          }
        ),
        if(h1_total && h1_outbound,
          do: %{
            metric_name: "server_h1_overhead_p95",
            scenario_number: 0,
            scenario_name: "Server Telemetry",
            value: max((h1_total["p95"] || 0) - (h1_outbound["p95"] || 0), 0) / 1000,
            unit: "ms",
            test_run_id: run_id
          }
        ),
        if(h2_total && h2_outbound,
          do: %{
            metric_name: "server_h2_overhead_avg",
            scenario_number: 0,
            scenario_name: "Server Telemetry",
            value: max((h2_total["avg"] || 0) - (h2_outbound["avg"] || 0), 0) / 1000,
            unit: "ms",
            test_run_id: run_id
          }
        ),
        if(h2_total && h2_outbound,
          do: %{
            metric_name: "server_h2_overhead_p95",
            scenario_number: 0,
            scenario_name: "Server Telemetry",
            value: max((h2_total["p95"] || 0) - (h2_outbound["p95"] || 0), 0) / 1000,
            unit: "ms",
            test_run_id: run_id
          }
        )
      ]
      |> Enum.reject(&is_nil/1)

    Enum.each(metrics, fn metric ->
      case PerformanceMetric.create(metric, actor: actor) do
        {:ok, _} ->
          :ok

        {:error, error} ->
          Logger.error("Failed to create server overhead metric: #{inspect(error)}")
      end
    end)
  end

  defp load_parsed_metrics(protocol, project_root, raw_output) do
    reports_dir = Path.join([project_root, "load_test", "reports"])

    # Find the most recent JSON file for this protocol
    json_metrics =
      case File.ls(reports_dir) do
        {:ok, files} ->
          # Match: <protocol>_YYYYMMDD_HHMMSS.json (format must match load_test report output)
          # This prevents "http2" from matching "http2_http1_*.json"
          pattern = ~r/^#{Regex.escape(protocol)}_\d{8}_\d{6}\.json$/

          files
          |> Enum.filter(&String.match?(&1, pattern))
          |> Enum.sort(:desc)
          |> Enum.take(1)
          |> case do
            [latest] ->
              path = Path.join(reports_dir, latest)
              MetricsParser.parse_json_results(path)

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
      ReactiveProxy.PubSub,
      @pubsub_topic,
      {:run_created, run_id}
    )
  end

  defp broadcast_run_completed(run_id) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      @pubsub_topic,
      {:run_completed, run_id}
    )
  end

  defp determine_load_test_status(exit_code, output) do
    failed_setup =
      String.contains?(output, "Failed to enable metrics") or
        String.contains?(output, "Test mode not enabled")

    cond do
      exit_code != 0 -> :failed
      failed_setup -> :error
      true -> :passed
    end
  end

  defp count_unique_scenarios(parsed_metrics) do
    parsed_metrics
    |> Enum.map(& &1.scenario_number)
    |> Enum.uniq()
    |> length()
  end

  defp log_ash_error({:ok, result}, _context), do: {:ok, result}

  defp log_ash_error({:error, error}, context) do
    Logger.error("Observatory: failed to #{context}: #{inspect(error)}")
    {:error, error}
  end

  defp load_test_tenant_id do
    case ReactiveProxy.Accounts.Tenant
         |> Ash.Query.filter(name == "Load Test")
         |> Ash.Query.select([:id])
         |> Ash.Query.limit(1)
         |> Ash.read(actor: ReactiveProxy.SystemActor.new()) do
      {:ok, [tenant | _]} ->
        {:ok, tenant.id}

      {:ok, []} ->
        Logger.error("Observatory: 'Load Test' tenant not found")
        {:error, :load_test_tenant_not_found}

      {:error, error} ->
        Logger.error("Observatory: failed to query 'Load Test' tenant: #{inspect(error)}")
        {:error, :load_test_tenant_not_found}
    end
  end

  defp read_api_key do
    read_api_key_file(".system_test_api_key")
  end

  defp read_load_test_api_key do
    read_api_key_file(".load_test_api_key")
  end

  defp read_api_key_file(filename) do
    project_root = File.cwd!()

    case File.read(Path.join(project_root, filename)) do
      {:ok, key} ->
        {:ok, String.trim(key)}

      {:error, reason} ->
        Logger.error("Observatory: could not read #{filename}: #{inspect(reason)}")
        {:error, {:missing_api_key, filename}}
    end
  end

  defp get_current_sha(project_root) do
    case System.cmd("git", ["rev-parse", "HEAD"], cd: project_root, stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> "unknown"
    end
  end

  defp get_current_branch(project_root) do
    case System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
           cd: project_root,
           stderr_to_stdout: true
         ) do
      {branch, 0} -> String.trim(branch)
      _ -> "unknown"
    end
  end

  # Configuration via system environment variables:
  #
  # Scheduling (compile-time, set in config.exs):
  #   OBSERVATORY_SYSTEM_CRON: cron schedule for system tests (default: "0 * * * *" = hourly)
  #   OBSERVATORY_LOAD_CRON:   cron schedule for load tests   (default: "0 2 * * *" = daily 2am UTC)
  #
  # Load test options (runtime):
  #   OBSERVATORY_PROTOCOLS:     comma-separated list of protocols (default: all 10)
  #   OBSERVATORY_SCENARIOS:     comma-separated scenario numbers  (default: "1,2,3,4")
  #   OBSERVATORY_WARMUP_ROUNDS: warmup rounds before measuring    (default: "1")
  #   LOAD_TEST_MULTIPLIER:      request count multiplier           (default: none)
  defp protocols_from_args(args) do
    case Map.get(args, "protocols") do
      protocols when is_list(protocols) and protocols != [] ->
        Enum.filter(protocols, &(&1 in @default_protocols))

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

  defp configured_protocols do
    case System.get_env("OBSERVATORY_PROTOCOLS") do
      nil -> @default_protocols
      "" -> @default_protocols
      protocols -> String.split(protocols, ",", trim: true) |> Enum.map(&String.trim/1)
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

  defp configured_multiplier do
    case System.get_env("LOAD_TEST_MULTIPLIER") do
      nil -> @default_multiplier
      "" -> @default_multiplier
      multiplier -> multiplier
    end
  end

  defp configured_payload do
    case System.get_env("OBSERVATORY_PAYLOAD") do
      nil -> @default_payloads
      "" -> @default_payloads
      payloads -> String.split(payloads, ",", trim: true) |> Enum.map(&String.trim/1)
    end
  end
end
