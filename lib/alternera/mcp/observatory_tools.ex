defmodule Alternera.Mcp.ObservatoryTools do
  @moduledoc """
  MCP tools for Observatory: system test, load test, conformance-suite and
  Maven download
  execution, run history, and metrics.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.ApiKey
  alias Alternera.Observatory
  alias Alternera.Observatory.LoadMultiplier
  alias Alternera.Observatory.{PerformanceMetric, Schedule, Target, TestResult, TestRun}
  alias Alternera.Observatory.{PullWorker, TestWorker}
  require Ash.Query
  require Logger

  # Protocol list is single-sourced from Observatory.protocols/0 (027) — this
  # copy had drifted from the LiveView's (missing http2c, websocket_tls).
  @load_test_scenarios %{1 => "Light", 2 => "Medium", 3 => "Heavy", 4 => "Peak", 5 => "Overload"}
  @valid_payloads ~w(small medium large)
  @warmup_options ~w(0 1 2 3)

  actions do
    # ── System Tests ──────────────────────────────────────────────────

    action :list_system_test_files, :map do
      description """
      List available system test files.

      Returns sorted list of test file paths (e.g. "system_test/proxy_flow_test.exs").
      """

      run fn _input, _context ->
        files = TestWorker.list_system_test_files() |> Enum.sort()
        {:ok, %{files: files, count: length(files)}}
      end
    end

    action :run_system_tests, :map do
      description """
      Run system tests. Returns immediately with a run_id to poll via get_test_run.

      Modes:
      - all: run all system test files (default)
      - failed: re-run files that failed in the last run
      - files: run specific files (provide test_files array)
      """

      argument :mode, :atom do
        description "Run mode: all, failed, or files"
        default :all
        constraints one_of: [:all, :failed, :files]
      end

      argument :test_files, {:array, :string} do
        description "Specific test files to run (only used when mode is 'files')"
      end

      argument :target, :string do
        description "Target name to run against (non-local targets require a super_admin key). Default: the local target"
      end

      run fn input, context ->
        try do
          if TestRun.has_active_run?(:system) do
            {:error, "A system test is already running"}
          else
            actor = Map.get(context, :actor)
            ensure_runner_available!()
            target_args = resolve_target_args!(input.arguments[:target], actor)

            config =
              case input.arguments[:mode] || :all do
                :all ->
                  %{}

                :failed ->
                  case last_failed_system_test_files() do
                    [] -> throw({:error, "No failed tests found in last run"})
                    files -> %{"test_files" => files}
                  end

                :files ->
                  case input.arguments[:test_files] do
                    nil -> throw({:error, "test_files required when mode is 'files'"})
                    [] -> throw({:error, "test_files cannot be empty"})
                    files -> %{"test_files" => files}
                  end
              end

            args =
              config
              |> Map.merge(%{"test_type" => "system", "trigger" => "manual"})
              |> Map.merge(target_args)
              |> Map.merge(triggered_by_args(actor, context))

            case args |> PullWorker.new() |> Oban.insert() do
              {:ok, _job} ->
                {:ok,
                 %{
                   status: "queued",
                   message: "System tests queued. Use list_test_runs to check progress."
                 }}

              {:error, reason} ->
                Logger.error(
                  "Observatory MCP: failed to enqueue system tests: #{inspect(reason)}"
                )

                {:error, "Failed to start system tests: #{inspect(reason)}"}
            end
          end
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    # ── Conformance Suites ────────────────────────────────────────────

    action :list_conformance_suites, :map do
      description """
      List the protocol-conformance suites the Observatory can run
      (h2spec for HTTP/2, Autobahn for WebSocket in both directions), with
      what each one targets and whether this deployment can run it.
      """

      run fn _input, _context ->
        {:ok,
         %{
           suites:
             Enum.map(Alternera.Conformance.suites(), fn s ->
               %{
                 id: s.id,
                 name: s.name,
                 description: s.description,
                 target: s.target,
                 requires: Enum.map(s.requires, &to_string/1),
                 available: Alternera.Conformance.suite_available?(s),
                 unavailable_reason: Alternera.Conformance.unavailable_reason(s)
               }
             end),
           runner_available: Alternera.Conformance.runner_available?()
         }}
      end
    end

    action :run_conformance_tests, :map do
      description """
      Run a protocol-conformance suite (default: h2spec-reverse) against the local
      target. Returns immediately; poll with get_test_run. Results are one
      row per suite case plus a diff against the previous run of the same
      suite — a failing case is a finding to triage, not a gate.
      """

      argument :suite, :string do
        description "Suite id from list_conformance_suites (default: h2spec-reverse)"
      end

      argument :sections, {:array, :string} do
        description """
        Optional case patterns to restrict the run to. h2spec takes spec
        sections such as ["http2/6.5", "hpack"]; Autobahn takes case-id
        globs such as ["6.*", "9.1.1"]. A restricted run is only diffed
        against previous runs of the SAME selection.
        """
      end

      argument :exclude_cases, {:array, :string} do
        description """
        Optional case patterns to skip, e.g. ["9.*", "12.*", "13.*"] to
        drop Autobahn's slowest families.
        """
      end

      argument :target, :string do
        description "Target name (must be the local target — conformance suites dial back to 127.0.0.1)"
      end

      run fn input, context ->
        try do
          suite = input.arguments[:suite] || Alternera.Conformance.default_suite_id()

          cond do
            not Alternera.Conformance.valid_suite?(suite) ->
              {:error, "Unknown conformance suite #{inspect(suite)}; see list_conformance_suites"}

            not Alternera.Conformance.suite_available?(suite) ->
              {:error, Alternera.Conformance.unavailable_reason(suite)}

            (invalid = invalid_case_patterns(input.arguments)) != [] ->
              Logger.warning(
                "Observatory MCP: refused conformance run with invalid case patterns: #{inspect(invalid)}"
              )

              {:error,
               "Invalid case pattern(s) #{inspect(invalid)}: each must be one token " <>
                 "without whitespace or commas, not starting with \"-\""}

            TestRun.has_active_run?(:conformance) ->
              {:error, "A conformance suite is already running"}

            true ->
              actor = Map.get(context, :actor)
              ensure_runner_available!()
              target_args = resolve_target_args!(input.arguments[:target], actor)

              config = %{"suite" => suite}

              config =
                case input.arguments[:sections] do
                  [_ | _] = sections -> Map.put(config, "sections", sections)
                  _ -> config
                end

              config =
                case input.arguments[:exclude_cases] do
                  [_ | _] = exclude -> Map.put(config, "exclude_cases", exclude)
                  _ -> config
                end

              args =
                config
                |> Map.merge(%{"test_type" => "conformance", "trigger" => "manual"})
                |> Map.merge(target_args)
                |> Map.merge(triggered_by_args(actor, context))

              case args |> PullWorker.new() |> Oban.insert() do
                {:ok, _job} ->
                  {:ok,
                   %{
                     status: "queued",
                     suite: suite,
                     message: "Conformance suite queued. Use list_test_runs to check progress."
                   }}

                {:error, reason} ->
                  Logger.error(
                    "Observatory MCP: failed to enqueue conformance suite: #{inspect(reason)}"
                  )

                  {:error, "Failed to start conformance suite: #{inspect(reason)}"}
              end
          end
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    action :run_download_test, :map do
      description """
      Run the Maven large-file download verification (default: http1). The run
      resolves a large dependency tree twice — direct and through the proxy —
      and SHA-256 compares every artifact. Returns immediately; poll with
      get_test_run. A failing artifact is a forwarding defect, not a finding
      to triage. Needs docker on the target's runner host: Maven runs in a
      sidecar container.
      """

      argument :protocol, :string do
        description "http1 (HTTP/1.1 over TLS), http2, or both (runs one after the other)"
      end

      argument :target, :string do
        description "Target name (defaults to the local target)"
      end

      run fn input, context ->
        try do
          protocol = input.arguments[:protocol] || hd(Alternera.Download.protocols())

          cond do
            protocol != "both" and not Alternera.Download.protocol?(protocol) ->
              {:error,
               "Unknown download protocol #{inspect(protocol)}; " <>
                 "expected one of #{Enum.join(Alternera.Download.protocols(), ", ")} or both"}

            refusal = Alternera.Observatory.download_refusal() ->
              {:error, refusal}

            true ->
              actor = Map.get(context, :actor)
              ensure_runner_available!()
              target_args = resolve_target_args!(input.arguments[:target], actor)

              args =
                %{"protocol" => protocol}
                |> Map.merge(%{"test_type" => "download", "trigger" => "manual"})
                |> Map.merge(target_args)
                |> Map.merge(triggered_by_args(actor, context))

              case args |> PullWorker.new() |> Oban.insert() do
                {:ok, _job} ->
                  {:ok,
                   %{
                     status: "queued",
                     protocol: protocol,
                     message: "Download run queued. Use list_test_runs to check progress."
                   }}

                {:error, reason} ->
                  Logger.error(
                    "Observatory MCP: failed to enqueue download run: #{inspect(reason)}"
                  )

                  {:error, "Failed to start download run: #{inspect(reason)}"}
              end
          end
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    # ── Load Tests ────────────────────────────────────────────────────

    action :list_load_test_options, :map do
      description """
      List available load test configuration options.

      Returns protocols, scenarios, payload sizes, HTTP methods, warmup options,
      and the pipeline presets (each with the protocols, doors, pipeline
      profiles and modes it runs).
      """

      run fn _input, _context ->
        {:ok,
         %{
           protocols: Observatory.protocols(),
           scenarios:
             Enum.map(@load_test_scenarios, fn {num, name} -> %{number: num, name: name} end)
             |> Enum.sort_by(& &1.number),
           payloads: @valid_payloads,
           methods: Observatory.http_methods(),
           warmup_options: @warmup_options,
           presets: Observatory.presets()
         }}
      end
    end

    action :run_load_test, :map do
      description """
      Run load tests. Returns immediately with status to poll via list_test_runs / get_test_run.

      Parameters:
      - protocols: list of protocols to test (use list_load_test_options to see available)
      - payloads: list of payload sizes (small, medium, large). Default: ["small"]
      - methods: HTTP methods mixed into every run (get, post, put, patch, delete). Default: ["get"]. WebSocket protocols ignore it.
      - warmup: warmup rounds before measuring (0-3). Default: "1"
      - multiplier: request count multiplier (e.g. "2.0" doubles requests). Default: "1"
      - preset: a pipeline preset (pipeline-smoke, pipeline-full-forward,
        pipeline-full-reverse, pipeline-large, json-index, json-write,
        json-validate, json-script): runs the load tests through
        pipeline profiles at the forward and/or reverse door, in both
        evaluation modes, one child run per combination labelled
        pl-<profile>-<door>-<mode>-<protocol>. It supplies its own protocols,
        payloads, methods and pipeline axes; any of those given here win. Its
        runs take the configured scenarios, as every other load run does.
      - pipeline_profiles, doors, modes: run through pipelines without a
        preset, e.g. one profile at one door in one mode for a single
        pipeline run. Without a profile it is a plain load run; doors
        default to ["forward"] and modes to ["interpreted"]. Doors or modes without a
        profile are refused. The reverse door takes only http, https and
        http2; other protocols are skipped there.
      """

      argument :protocols, {:array, :string} do
        description "Protocols to test (e.g. ['http', 'https', 'http2']); optional with a preset"
        default []
      end

      argument :preset, :string do
        description "Pipeline preset: pipeline-smoke, pipeline-full-forward, pipeline-full-reverse, pipeline-large, json-index, json-write, json-validate or json-script"
      end

      argument :payloads, {:array, :string} do
        description "Payload sizes: small, medium, large"
        default ["small"]
      end

      argument :pipeline_profiles, {:array, :string} do
        description "Pipeline profiles to run through (see list_load_test_options); empty = no pipeline"
        default []
      end

      argument :doors, {:array, :string} do
        description "Doors for the pipeline profiles: forward, reverse. Default: forward"
        default []
      end

      argument :modes, {:array, :string} do
        description "Evaluation modes for the pipeline profiles: interpreted, compiled. Default: interpreted"
        default []
      end

      argument :methods, {:array, :string} do
        description "HTTP methods: get, post, put, patch, delete"
        default ["get"]
      end

      argument :warmup, :string do
        description "Warmup rounds: 0, 1, 2, or 3"
        default "1"
      end

      argument :multiplier, :string do
        description "Request multiplier (e.g. '1', '2.0', '0.5')"
        default "1"
      end

      argument :target, :string do
        description "Target name to run against (non-local targets require a super_admin key). Default: the local target"
      end

      run fn input, context ->
        try do
          protocols = input.arguments[:protocols] || []
          payloads = input.arguments[:payloads] || ["small"]
          preset = input.arguments[:preset]

          if preset != nil and not Map.has_key?(Observatory.presets(), preset),
            do:
              throw(
                {:error,
                 "Unknown preset #{preset}. Known: #{Enum.join(Map.keys(Observatory.presets()), ", ")}"}
              )

          if protocols == [] and preset == nil,
            do: throw({:error, "Select at least one protocol, or a preset"})

          invalid = Enum.reject(protocols, &(&1 in Observatory.protocols()))
          if invalid != [], do: throw({:error, "Invalid protocols: #{Enum.join(invalid, ", ")}"})

          invalid_payloads = Enum.reject(payloads, &(&1 in @valid_payloads))

          if invalid_payloads != [],
            do: throw({:error, "Invalid payloads: #{Enum.join(invalid_payloads, ", ")}"})

          methods = input.arguments[:methods] || ["get"]
          if methods == [], do: throw({:error, "Select at least one HTTP method"})

          invalid_methods = Enum.reject(methods, &(&1 in Observatory.http_methods()))

          if invalid_methods != [],
            do: throw({:error, "Invalid methods: #{Enum.join(invalid_methods, ", ")}"})

          axes = pipeline_axes_args!(input.arguments, preset)

          warmup = input.arguments[:warmup] || "1"

          if warmup not in @warmup_options,
            do: throw({:error, "Invalid warmup: #{warmup}. Must be 0-3"})

          # The script expands it unquoted: anything but a number would
          # become further options of the load test (`LoadMultiplier`).
          multiplier =
            case LoadMultiplier.parse(input.arguments[:multiplier] || "1") do
              {:ok, multiplier} ->
                multiplier

              :error ->
                Logger.warning(
                  "MCP run_load_test refused: multiplier #{inspect(input.arguments[:multiplier])}"
                )

                throw(
                  {:error,
                   "Invalid multiplier: #{inspect(input.arguments[:multiplier])}. " <>
                     "Must be a number from #{LoadMultiplier.range()}"}
                )
            end

          if TestRun.has_active_run?(:load) do
            {:error, "A load test is already running"}
          else
            actor = Map.get(context, :actor)
            ensure_runner_available!()
            target_args = resolve_target_args!(input.arguments[:target], actor)

            load_config =
              if preset do
                # The preset's protocols, payloads and methods stand unless
                # the call named its own (TestWorker expands the preset).
                %{
                  "preset" => preset,
                  "warmup" => warmup,
                  "multiplier" => multiplier
                }
                |> put_unless_default("protocols", protocols, [])
                |> put_unless_default("payloads", payloads, ["small"])
                |> put_unless_default("methods", methods, ["get"])
              else
                %{
                  "protocols" => protocols,
                  "payloads" => payloads,
                  "methods" => methods,
                  "warmup" => warmup,
                  "multiplier" => multiplier
                }
              end

            load_config = Map.merge(load_config, axes)

            args =
              load_config
              |> Map.merge(%{"test_type" => "load", "trigger" => "manual"})
              |> Map.merge(target_args)
              |> Map.merge(triggered_by_args(actor, context))

            case args |> PullWorker.new() |> Oban.insert() do
              {:ok, _job} ->
                {:ok,
                 %{
                   status: "queued",
                   config: load_config,
                   message: "Load tests queued. Use list_test_runs to check progress."
                 }}

              {:error, reason} ->
                Logger.error("Observatory MCP: failed to enqueue load tests: #{inspect(reason)}")
                {:error, "Failed to start load tests: #{inspect(reason)}"}
            end
          end
        catch
          {:error, msg} -> {:error, msg}
        end
      end
    end

    # ── Targets & Schedules (027) ─────────────────────────────────────

    action :list_targets, :map do
      description """
      List Observatory test targets (hosts test runs execute against).

      Never returns API-key material — only booleans indicating whether keys
      are configured. Use a target's name as the `target` argument of
      run_system_tests / run_load_test.
      """

      run fn _input, _context ->
        case Ash.read(Target, actor: Alternera.SystemActor.new()) do
          {:ok, targets} ->
            {:ok,
             %{
               targets:
                 targets
                 |> Enum.sort_by(&{!&1.is_local, &1.name})
                 |> Enum.map(fn t ->
                   %{
                     name: t.name,
                     is_local: t.is_local,
                     enabled: t.enabled,
                     proxy: "#{t.proxy_host}:#{t.proxy_port}",
                     phoenix: "#{t.phoenix_scheme}://#{t.phoenix_host}:#{t.phoenix_port}",
                     has_system_key: t.encrypted_system_api_key != nil,
                     has_load_key: t.encrypted_load_api_key != nil,
                     telemetry_node: t.telemetry_node
                   }
                 end),
               count: length(targets),
               runner_available: Observatory.runner_available?()
             }}

          {:error, error} ->
            Logger.error("Observatory MCP: failed to list targets: #{inspect(error)}")
            {:error, "Failed to list targets: #{inspect(error)}"}
        end
      end
    end

    action :list_schedules, :map do
      description """
      List Observatory test schedules (DB-driven cron schedules; edited in
      the Observatory UI's Config tab).
      """

      run fn _input, _context ->
        actor = Alternera.SystemActor.new()

        case Ash.read(Schedule, actor: actor, load: [:target]) do
          {:ok, schedules} ->
            {:ok,
             %{
               schedules:
                 Enum.map(schedules, fn s ->
                   %{
                     id: s.id,
                     name: s.name,
                     enabled: s.enabled,
                     cron_schedule: s.cron_schedule,
                     test_type: to_string(s.test_type),
                     target: s.target && s.target.name,
                     options: s.options,
                     last_run_at: s.last_run_at,
                     last_run_id: s.last_run_id
                   }
                 end),
               count: length(schedules)
             }}

          {:error, error} ->
            Logger.error("Observatory MCP: failed to list schedules: #{inspect(error)}")
            {:error, "Failed to list schedules: #{inspect(error)}"}
        end
      end
    end

    # ── Test Runs ─────────────────────────────────────────────────────

    action :list_test_runs, :map do
      description """
      List test runs with optional filtering.

      Returns run history with status, counts, timing, and config. A load run
      with pipeline axes (spec 047) carries its door, pipeline_profile and
      pipeline_mode; they are null for any other run.
      """

      argument :type, :atom do
        description "Filter by type: system, load, conformance, or download"
        constraints one_of: [:system, :load, :conformance, :download]
      end

      argument :protocol, :string do
        description "Filter by protocol (e.g. http2)"
      end

      argument :door, :string do
        description "Filter load runs by door: forward or reverse"
      end

      argument :pipeline_profile, :string do
        description "Filter load runs by pipeline profile (e.g. none, transform:full)"
      end

      argument :pipeline_mode, :string do
        description "Filter load runs by pipeline mode: interpreted or compiled"
      end

      argument :status, :atom do
        description "Filter by status: pending, running, passed, failed, error"
        constraints one_of: [:pending, :running, :passed, :failed, :error]
      end

      argument :limit, :integer do
        description "Maximum number of results"
        default 25
        constraints max: 100, min: 1
      end

      run fn input, context ->
        try do
          import Ash.Query
          caller = Map.get(context, :actor)
          actor = Alternera.SystemActor.new()

          query =
            TestRun
            |> sort(inserted_at: :desc)
            |> limit(input.arguments[:limit] || 25)

          query =
            case input.arguments[:type] do
              nil -> query
              type -> filter query, type == ^type
            end

          query =
            case input.arguments[:status] do
              nil -> query
              status -> filter query, status == ^status
            end

          query =
            Enum.reduce([:protocol, :door, :pipeline_profile, :pipeline_mode], query, fn field,
                                                                                         query ->
              case input.arguments[field] do
                nil -> query
                value -> filter(query, ^ref(field) == ^value)
              end
            end)

          case Ash.read(query, actor: actor) do
            {:ok, runs} ->
              {:ok,
               %{
                 runs: Enum.map(runs, &format_run_summary(&1, caller)),
                 count: length(runs)
               }}

            {:error, error} ->
              Logger.error("Observatory MCP: failed to list test runs: #{inspect(error)}")
              {:error, "Failed to list test runs: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_test_runs: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_test_run, :map do
      description """
      Get full details for a test run.

      For system test runs: includes individual test results (pass/fail/error per test).
      For load test runs: includes performance metrics grouped by scenario.
      Also includes raw_output, failure_summary, git info, and server_metrics.
      """

      argument :run_id, :string do
        description "UUID of the test run"
        allow_nil? false
      end

      run fn input, context ->
        try do
          caller = Map.get(context, :actor)
          actor = Alternera.SystemActor.new()

          case Ash.get(TestRun, input.arguments[:run_id], actor: actor) do
            {:ok, run} ->
              details = load_run_details(run, actor, caller)
              {:ok, details}

            {:error, _} ->
              {:error, "Test run not found"}
          end
        rescue
          error ->
            Logger.error("Error in get_test_run: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_test_run_failures, :map do
      description """
      Get failures and errors for a specific test run.

      Returns only failed/errored test results with error messages and stacktraces.
      Useful for quickly seeing what went wrong without fetching all results.
      """

      argument :run_id, :string do
        description "UUID of the test run"
        allow_nil? false
      end

      run fn input, _context ->
        try do
          actor = Alternera.SystemActor.new()

          case Ash.get(TestRun, input.arguments[:run_id], actor: actor) do
            {:ok, run} ->
              failures =
                TestResult
                |> Ash.Query.filter(test_run_id == ^run.id and status in [:fail, :error])
                |> Ash.Query.sort([:test_file])
                |> Ash.read!(actor: actor)

              {:ok,
               %{
                 run_id: run.id,
                 type: to_string(run.type),
                 status: to_string(run.status),
                 failure_summary: run.failure_summary,
                 failures:
                   Enum.map(failures, fn r ->
                     %{
                       test_file: r.test_file,
                       test_name: r.test_name,
                       status: to_string(r.status),
                       error_message: r.error_message,
                       stacktrace: r.stacktrace,
                       duration_us: r.duration_us
                     }
                   end),
                 count: length(failures)
               }}

            {:error, _} ->
              {:error, "Test run not found"}
          end
        rescue
          error ->
            Logger.error("Error in get_test_run_failures: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_test_run_metrics, :map do
      description """
      Get performance metrics for a load test run, grouped by scenario.

      Returns metrics like request_rate, latency_p50, latency_p99, error_rate, etc.
      organized by scenario number (1=Light, 2=Medium, 3=Heavy, 4=Peak, 5=Overload).
      """

      argument :run_id, :string do
        description "UUID of the test run"
        allow_nil? false
      end

      run fn input, context ->
        try do
          caller = Map.get(context, :actor)
          actor = Alternera.SystemActor.new()

          case Ash.get(TestRun, input.arguments[:run_id], actor: actor) do
            {:ok, run} ->
              if run.type != :load do
                {:error, "Run #{run.id} is a #{run.type} run, not a load test"}
              else
                metrics =
                  PerformanceMetric
                  |> Ash.Query.filter(test_run_id == ^run.id)
                  |> Ash.Query.sort([:scenario_number, :metric_name])
                  |> Ash.read!(actor: actor)

                grouped =
                  metrics
                  |> Enum.group_by(& &1.scenario_number)
                  |> Enum.map(fn {scenario_num, scenario_metrics} ->
                    %{
                      scenario_number: scenario_num,
                      scenario_name:
                        Map.get(@load_test_scenarios, scenario_num, "Scenario #{scenario_num}"),
                      metrics:
                        Enum.map(scenario_metrics, fn m ->
                          %{
                            name: m.metric_name,
                            value: m.value,
                            unit: m.unit
                          }
                        end)
                    }
                  end)
                  |> Enum.sort_by(& &1.scenario_number)

                {:ok,
                 %{
                   run_id: run.id,
                   protocol: run.protocol,
                   payload: run.payload,
                   status: to_string(run.status),
                   config: redacted_config(run.config, caller),
                   scenarios: grouped
                 }}
              end

            {:error, _} ->
              {:error, "Test run not found"}
          end
        rescue
          error ->
            Logger.error("Error in get_test_run_metrics: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Read-only tools: any authenticated role
    policy action([
             :list_system_test_files,
             :list_load_test_options,
             :list_conformance_suites,
             :list_test_runs,
             :get_test_run,
             :get_test_run_failures,
             :get_test_run_metrics
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Target/schedule configuration is instance-level operator data (targets
    # carry other environments' hosts and stored credentials): super_admin
    # only. Lesser roles run against the implicit local target.
    policy action([:list_targets, :list_schedules]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:super_admin]}
    end

    # Execution tools: test_admin or tenant_admin
    policy action([
             :run_system_tests,
             :run_load_test,
             :run_conformance_tests,
             :run_download_test
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :test_admin]}
    end
  end

  # ── Private Helpers ───────────────────────────────────────────────

  defp format_run_summary(run, caller) do
    config = redacted_config(run.config, caller)
    target_snapshot = config && config["target_snapshot"]

    %{
      id: run.id,
      type: to_string(run.type),
      status: to_string(run.status),
      trigger: to_string(run.trigger),
      protocol: run.protocol,
      payload: run.payload,
      door: run.door,
      pipeline_profile: run.pipeline_profile,
      pipeline_mode: run.pipeline_mode,
      config: config,
      target: target_snapshot && target_snapshot["name"],
      target_snapshot: target_snapshot,
      schedule_id: run.schedule_id,
      self_update_ran: run.self_update_ran,
      git_branch: run.git_branch,
      git_sha: run.git_sha,
      started_at: run.started_at,
      finished_at: run.finished_at,
      total_tests: run.total_tests,
      passed_count: run.passed_count,
      failed_count: run.failed_count,
      skipped_count: run.skipped_count,
      failure_summary: run.failure_summary,
      inserted_at: run.inserted_at
    }
  end

  # Targets' host/port details are super_admin-only (same intent as the
  # list_targets gate — review finding on PR #70): run payloads keep the
  # target NAME for lesser roles but strip the snapshot's host topology.
  defp redacted_config(nil, _caller), do: nil

  defp redacted_config(config, caller) do
    if super_admin?(caller) do
      config
    else
      case config["target_snapshot"] do
        %{"name" => name} -> Map.put(config, "target_snapshot", %{"name" => name})
        _ -> config
      end
    end
  end

  defp load_run_details(run, actor, caller) do
    base = format_run_summary(run, caller)

    base =
      Map.merge(base, %{
        raw_output: run.raw_output,
        server_metrics: run.server_metrics,
        git_commit_message: run.git_commit_message
      })

    case run.type do
      # Conformance runs share the per-row shape: test_file = case id,
      # test_name = case title, error_message = expected/got detail.
      type when type in [:system, :conformance, :download] ->
        results =
          TestResult
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.Query.sort([:status, :test_file])
          |> Ash.read!(actor: actor)

        Map.put(
          base,
          :test_results,
          Enum.map(results, fn r ->
            %{
              test_file: r.test_file,
              test_name: r.test_name,
              status: to_string(r.status),
              duration_us: r.duration_us,
              error_message: r.error_message,
              stacktrace: r.stacktrace
            }
          end)
        )

      :load ->
        metrics =
          PerformanceMetric
          |> Ash.Query.filter(test_run_id == ^run.id)
          |> Ash.Query.sort([:scenario_number, :metric_name])
          |> Ash.read!(actor: actor)

        grouped =
          metrics
          |> Enum.group_by(& &1.scenario_number)
          |> Enum.map(fn {num, ms} ->
            %{
              scenario_number: num,
              scenario_name: Map.get(@load_test_scenarios, num, "Scenario #{num}"),
              metrics:
                Enum.map(ms, fn m -> %{name: m.metric_name, value: m.value, unit: m.unit} end)
            }
          end)
          |> Enum.sort_by(& &1.scenario_number)

        Map.put(base, :performance_metrics, grouped)
    end
  end

  # Throws {:error, msg} (caught by the enclosing try) when the runner bundle
  # is absent — runs must be refused up front, not fail opaquely later.
  defp invalid_case_patterns(arguments) do
    [:sections, :exclude_cases]
    |> Enum.flat_map(&(arguments[&1] || []))
    |> Enum.reject(&Alternera.Conformance.valid_case_pattern?/1)
  end

  # The pipeline axes a run_load_test call named, as run-config keys, each
  # checked against its vocabulary. Only the axes given are carried: with a
  # preset they replace its own, without one a profile is needed before
  # doors or modes mean anything (TestWorker defaults the ones left out).
  defp pipeline_axes_args!(arguments, preset) do
    axes =
      for {argument, key, vocabulary} <- [
            {:pipeline_profiles, "pipeline_profiles", Observatory.pipeline_profiles()},
            {:doors, "doors", Observatory.load_doors()},
            {:modes, "modes", Observatory.pipeline_modes()}
          ],
          values = arguments[argument] || [],
          values != [],
          into: %{} do
        case Enum.reject(values, &(&1 in vocabulary)) do
          [] -> {key, Enum.uniq(values)}
          bad -> throw({:error, "Invalid #{key}: #{Enum.join(bad, ", ")}"})
        end
      end

    if preset == nil and axes != %{} and not Map.has_key?(axes, "pipeline_profiles"),
      do: throw({:error, "Select at least one pipeline profile to run doors or modes"})

    axes
  end

  # A preset run carries only the keys the caller actually set.
  defp put_unless_default(config, _key, default, default), do: config
  defp put_unless_default(config, key, value, _default), do: Map.put(config, key, value)

  defp ensure_runner_available! do
    unless Observatory.runner_available?() do
      Logger.error("Observatory MCP: run refused — runner bundle not available")
      throw({:error, "Observatory runner not available on this deployment"})
    end

    :ok
  end

  # Resolves the optional target-name argument to PullWorker args. nil means
  # "local" — omitted entirely, PullWorker defaults to the local target.
  # Selecting a NON-local target requires a super_admin key (option B of the
  # 027 authorization decision): targets carry other environments' hosts and
  # stored credentials, and per-tenant keys must not aim runs at them.
  # Throws {:error, msg} for unknown/disabled/forbidden names.
  defp resolve_target_args!(nil, _actor), do: %{}

  defp resolve_target_args!(name, actor) do
    case Target
         |> Ash.Query.filter(name == ^name)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: Alternera.SystemActor.new()) do
      {:ok, [%Target{enabled: false} | _]} ->
        throw({:error, "target disabled: #{name}"})

      {:ok, [%Target{is_local: false} = target | _]} ->
        if super_admin?(actor) do
          %{"target_id" => target.id}
        else
          Logger.warning(
            "Observatory MCP: non-super_admin key attempted a run against non-local target #{name}"
          )

          throw({:error, "running against a non-local target requires a super_admin API key"})
        end

      {:ok, [target | _]} ->
        %{"target_id" => target.id}

      {:ok, []} ->
        throw({:error, "unknown target: #{name}"})

      {:error, error} ->
        Logger.error("Observatory MCP: failed to resolve target #{name}: #{inspect(error)}")
        throw({:error, "Failed to resolve target: #{name}"})
    end
  end

  defp super_admin?(actor) do
    match?(
      %{role: :super_admin},
      ApiKey.from_actor(actor)
    )
  end

  # Attribution recorded onto the run's config (visible in run history) so
  # manual MCP-triggered runs are traceable to a key/tenant.
  defp triggered_by_args(actor, context) do
    api_key = ApiKey.from_actor(actor) || %{}

    info =
      %{
        "via" => "mcp",
        "api_key_role" => api_key |> Map.get(:role) |> to_string(),
        "tenant_id" => Map.get(api_key, :tenant_id) || Map.get(context, :tenant)
      }
      |> Enum.reject(fn {_k, v} -> v in [nil, ""] end)
      |> Map.new()

    %{"triggered_by" => info}
  end

  defp last_failed_system_test_files do
    actor = Alternera.SystemActor.new()

    with {:ok, [run | _]} <-
           TestRun
           |> Ash.Query.filter(type == :system and status in [:failed, :passed])
           |> Ash.Query.sort(finished_at: :desc)
           |> Ash.Query.limit(1)
           |> Ash.read(actor: actor),
         {:ok, results} <-
           TestResult
           |> Ash.Query.filter(test_run_id == ^run.id and status in [:fail, :error])
           |> Ash.read(actor: actor) do
      results
      |> Enum.map(& &1.test_file)
      |> Enum.uniq()
      |> Enum.sort()
    else
      _ -> []
    end
  end
end
