defmodule AlterneraProxy.Conformance.AutobahnRunner do
  @moduledoc """
  Runs the Autobahn|Testsuite (RFC 6455 + RFC 7692,
  https://github.com/crossbario/autobahn-testsuite) against a LIVE proxy's
  PLAIN reverse listener and produces the report described in
  `AlterneraProxy.Conformance`.

  Autobahn tests one side of a WebSocket connection at a time, so a proxy
  needs it twice — once with the fuzzer as the client (our server role)
  and once with the fuzzer as the server (our upstream-client role). Both
  roles live here behind `:role`; they are separate SUITES because their
  failing sets are unrelated and each needs its own run-to-run diff.

      role: :server        wstest fuzzingclient ─ws─► reverse :8080 ─► EchoWsUpstream (in process)
      role: :client        wstest testeeclient  ─ws─► reverse :8080 ─► wstest fuzzingserver :9001

  ## Why the plain listener

  `wstest` has no HTTP-proxy support, so the forward port would need
  CONNECT. The reverse listener routes by Host, carries WebSocket upgrades
  (`Streaming.WebSocketUpgrade` → `Streaming.WebSocketRelay`), and needs no
  certificate on `:8080`. Because the proxy dials the suite's upstream back
  on `127.0.0.1`, this only works against a LOCAL target.

  ## What is actually under test

  `WebSocketRelay` copies bytes verbatim, so the fuzzer never sees a frame
  the proxy composed. Three things are being measured: the 101 handshake
  (does `Sec-WebSocket-Extensions` survive, so compression is negotiated
  end to end), the relay's close semantics (`behaviorClose` — the only
  WebSocket semantics the proxy owns), and that the passive
  `WebSocketFrameRecorder` never lets a malformed frame reach the
  forwarding path. The last one is invisible in the case matrix; the
  report's `observations` carry what can be seen from outside.

  ## Docker only

  Autobahn ships as a Python 2.7 / PyPy image with a vendored wheel, so
  unlike the h2spec binary it is not baked into the release runner bundle.
  The suite registry declares `requires: [:docker]` and the Observatory
  greys it out where docker is absent.

  This module runs in the RUNNER's BEAM (`mix run --no-start`, see
  `conformance/suites/autobahn_server.exs`), not in the proxy's.
  """

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.AutobahnReport
  alias AlterneraProxy.Conformance.EchoWsUpstream
  alias AlterneraProxy.Conformance.Fixtures
  alias AlterneraProxy.Conformance.Waivers

  require Logger

  @local_hostname "localhost"
  @docker_hostname "host.docker.internal"
  @hostnames [@local_hostname, @docker_hostname]

  # Pinned: an image change would move the baseline without any code
  # changing, and the whole point of the run is the run-to-run diff.
  @docker_image "crossbario/autobahn-testsuite:25.10.1"

  # The full suite is ~500 cases and the 9.* family alone moves gigabytes
  # through the relay; 45 minutes leaves headroom under the Observatory
  # worker's 70-minute port timeout.
  @default_timeout_ms 45 * 60 * 1_000

  @fuzzingserver_port 9001

  # Autobahn's case families, used as the default slice boundaries for the
  # client role. 6.* (~145 cases) and 12.*/13.* (~108 each) dominate.
  @default_slices ~w(1.* 2.* 3.* 4.* 5.* 6.* 7.* 8.* 9.* 10.* 11.* 12.* 13.*)
  @fuzzingserver_ready_timeout_ms 60_000
  @report_settle_timeout_ms 30_000

  @type role :: :server | :client

  @type opts :: [
          role: role(),
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_http_port: pos_integer(),
          reports_dir: Path.t(),
          cases: [String.t()],
          exclude_cases: [String.t()],
          docker_image: String.t() | nil,
          fuzzingserver_port: pos_integer(),
          timeout_ms: pos_integer(),
          log: (String.t() -> any())
        ]

  @doc "Suite id for a role, as registered in `AlterneraProxy.Conformance`."
  @spec suite_id(role()) :: String.t()
  def suite_id(:server), do: "autobahn-server"
  def suite_id(:client), do: "autobahn-client"

  @doc """
  Builds `run/1` options from the runner environment.

  Unlike the h2spec script, which maps its two variables inline, the
  Autobahn surface IS the contract with `TestWorker.build_runner_env/3`
  and the shell runner — six variables, two of which decide what the
  run-to-run diff is allowed to compare against — so it lives here where
  it compiles and can be tested.

  Returns `{:error, message}` when a required variable is missing, so the
  suite script can exit 2 with something an operator can act on.
  """
  @spec opts_from_env(role(), keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(role, extra \\ []) do
    with {:ok, api_key} <- env_api_key(),
         {:ok, tenant_id} <- env_tenant_id() do
      {:ok,
       Keyword.merge(
         [
           role: role,
           api_base_url: env_api_base_url(),
           api_key: api_key,
           tenant_id: tenant_id,
           reverse_http_port: env_integer("CONFORMANCE_REVERSE_HTTP_PORT", 8080),
           reports_dir: env("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
           cases: env_patterns("CONFORMANCE_CASES"),
           exclude_cases: env_patterns("CONFORMANCE_EXCLUDE_CASES"),
           docker_image: System.get_env("AUTOBAHN_IMAGE"),
           fuzzingserver_port: env_integer("CONFORMANCE_FUZZINGSERVER_PORT", @fuzzingserver_port),
           timeout_ms: env_integer("AUTOBAHN_TIMEOUT_MS", @default_timeout_ms)
         ],
         extra
       )}
    end
  end

  defp env(name, default) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  defp env_integer(name, default) do
    case Integer.parse(env(name, "")) do
      {value, ""} when value > 0 -> value
      _ -> default
    end
  end

  # Autobahn case patterns are shell-hostile ("9.*"), so both separators
  # are accepted and quoting is the operator's business.
  defp env_patterns(name) do
    name |> env("") |> String.split([",", " "], trim: true)
  end

  defp env_api_base_url do
    env(
      "API_BASE_URL",
      "http://#{env("PHOENIX_HOST", "127.0.0.1")}:#{env("PHOENIX_PORT", "4000")}"
    )
  end

  defp env_api_key do
    case env("TEST_API_KEY", nil) do
      key when is_binary(key) ->
        {:ok, key}

      nil ->
        case File.read(".system_test_api_key") do
          {:ok, content} -> {:ok, String.trim(content)}
          {:error, _} -> {:error, "TEST_API_KEY not set and .system_test_api_key not found"}
        end
    end
  end

  defp env_tenant_id do
    case env("TEST_TENANT_ID", nil) do
      id when is_binary(id) -> {:ok, id}
      nil -> {:error, "TEST_TENANT_ID not set (the tenant the fixtures are created in)"}
    end
  end

  @doc """
  Runs the suite. Returns `{:ok, report}` when the fuzzer executed
  (regardless of how many cases failed) and `{:error, reason}` when it
  could not run. In both cases the JSON report is written to
  `opts[:reports_dir]`; on error it carries `"status" => "error"` so the
  Observatory run is marked `:error`, not `:failed`.
  """
  @spec run(opts()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Keyword.get(opts, :log, &IO.puts/1)
    role = Keyword.fetch!(opts, :role)
    suite = suite_id(role)
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)

    paths = paths(reports_dir, suite, stamp)
    File.mkdir_p!(paths.config)
    File.mkdir_p!(paths.reports)

    base = %{
      "schema" => 1,
      "suite" => suite,
      "started_at" => DateTime.to_iso8601(started_at),
      "selection" => selection(opts),
      "artifacts" => %{"reports_dir" => paths.reports, "log" => paths.log}
    }

    result =
      with {:ok, image} <- resolve_image(opts, log),
           :ok <- check_listener(opts),
           {:ok, cases, output, meta} <- with_fixtures(opts, image, paths, log) do
        File.write!(paths.log, output)
        cases = waive(cases, suite, log)
        summary = AutobahnReport.summary(cases)

        {:ok,
         Map.merge(base, %{
           "status" => "completed",
           "error" => nil,
           "runner" => "docker #{image}",
           "target" => %{
             "host" => @docker_hostname,
             "port" => Keyword.fetch!(opts, :reverse_http_port)
           },
           "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
           "selection" => executed_selection(opts, meta),
           "total" => summary.total,
           "passed" => summary.passed,
           "failed" => summary.failed,
           "skipped" => summary.skipped,
           "observations" => observations(cases, meta),
           "cases" => Enum.map(cases, &case_to_json/1)
         })}
      else
        {:error, reason} ->
          message = to_message(reason)
          Logger.error("[Conformance.#{suite}] #{message}")

          {:error, message,
           Map.merge(base, %{
             "status" => "error",
             "error" => message,
             "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
             "total" => 0,
             "passed" => 0,
             "failed" => 0,
             "skipped" => 0,
             "cases" => []
           })}
      end

    write_report(result, paths, suite, log)
  end

  defp write_report({:ok, report}, paths, suite, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{suite}] report written to #{paths.json}")
    {:ok, Map.put(report, "report_path", paths.json)}
  end

  defp write_report({:error, message, report}, paths, suite, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{suite}] ERROR: #{message}")
    log.("[#{suite}] report written to #{paths.json}")
    {:error, message}
  end

  defp paths(reports_dir, suite, stamp) do
    work = Path.join(reports_dir, "#{suite}_#{stamp}")

    %{
      json: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.json"),
      log: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.log"),
      work: work,
      config: Path.join(work, "config"),
      reports: Path.join(work, "reports"),
      stamp: stamp
    }
  end

  # `[]` means "the whole suite" on both sides, and is what the run-to-run
  # diff compares — a subset run must not report every case it never ran
  # as fixed.
  @doc false
  def selection(opts) do
    %{
      "cases" => opts |> Keyword.get(:cases, []) |> Enum.sort(),
      "exclude" => opts |> Keyword.get(:exclude_cases, []) |> Enum.sort()
    }
  end

  # A run that lost slices covered LESS than it was asked to, so what it
  # actually executed becomes its selection — otherwise the run-to-run diff
  # would compare it against a full run and report every case it never ran
  # as "fixed".
  defp executed_selection(opts, %{incomplete: [_ | _], executed: executed}) do
    %{selection(opts) | "cases" => Enum.sort(executed)}
  end

  defp executed_selection(opts, _meta), do: selection(opts)

  defp observations(cases, meta) do
    case Map.get(meta, :incomplete, []) do
      [] -> AutobahnReport.observations(cases)
      incomplete -> Map.put(AutobahnReport.observations(cases), "incomplete_slices", incomplete)
    end
  end

  # ── Preflight ────────────────────────────────────────────────────────

  defp resolve_image(opts, log) do
    image = Keyword.get(opts, :docker_image) || @docker_image

    cond do
      System.find_executable("docker") == nil ->
        {:error,
         "Autobahn runs only from its docker image — install docker, or run this suite on a " <>
           "target that has it"}

      image_present?(image) ->
        {:ok, image}

      true ->
        pull_image(image, log)
    end
  end

  defp image_present?(image) do
    {_output, status} =
      System.cmd("docker", ["image", "inspect", image], stderr_to_stdout: true)

    status == 0
  end

  defp pull_image(image, log) do
    log.("[autobahn] pulling #{image} (first run only, this takes a minute)")

    case System.cmd("docker", ["pull", image], stderr_to_stdout: true) do
      {_output, 0} ->
        {:ok, image}

      {output, status} ->
        {:error,
         "docker pull #{image} failed (#{status}): #{String.slice(output, 0, 300)} — " <>
           "set AUTOBAHN_IMAGE to an available tag if this one has been withdrawn"}
    end
  end

  defp check_listener(opts) do
    port = Keyword.fetch!(opts, :reverse_http_port)

    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        {:error,
         "plain reverse listener not reachable on 127.0.0.1:#{port} (#{inspect(reason)}) — " <>
           "start the target with ALTERNERA_REVERSE_PROXY_ENABLED=true or set " <>
           "CONFORMANCE_REVERSE_HTTP_PORT"}
    end
  end

  # ── Fixtures ─────────────────────────────────────────────────────────

  defp with_fixtures(opts, image, paths, log) do
    role = Keyword.fetch!(opts, :role)
    suite = suite_id(role)

    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: suite
      )

    # Unwinds innermost-first: site → upstream → protocols → reverse-proxy
    # flag. WS upgrades are gated on `:ws` inbound and an H1 protocol
    # outbound, and both gates fail closed with a proxy-generated 400 that
    # would look like ~500 red cases.
    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      Fixtures.with_protocols(api, log, [:ws], [:http1], fn ->
        with_upstream(role, opts, image, paths, log, fn upstream_port ->
          Fixtures.with_site(
            api,
            log,
            @hostnames,
            site_attributes(role, upstream_port),
            fn _site_id ->
              # SiteCache refresh is synchronous with the write on the
              # serving node; small settle margin for good measure.
              Process.sleep(300)
              execute(role, opts, image, paths, log)
            end
          )
        end)
      end)
    end)
  end

  defp site_attributes(role, upstream_port) do
    %{
      upstream_scheme: "http",
      upstream_host: "127.0.0.1",
      upstream_port: upstream_port,
      host_header_policy: host_header_policy(role)
    }
  end

  # The client role's upstream is wstest's own fuzzingserver, and Autobahn
  # (Twisted) REFUSES the upgrade with `400 missing port in HTTP Host
  # header ... and server runs on non-standard port 9001` unless the Host
  # it receives names its own port. Preserving the inbound Host — the
  # default, and what the server role uses so the default path is the one
  # under test — makes every case fail before it starts.
  defp host_header_policy(:client), do: "rewrite"
  defp host_header_policy(:server), do: "preserve"

  # Server role: the peer the fuzzer talks THROUGH the proxy to. In
  # process, because Autobahn's own echoserver never negotiates
  # permessage-deflate (see `EchoWsUpstream`).
  defp with_upstream(:server, _opts, _image, _paths, log, fun) do
    case EchoWsUpstream.start_link() do
      {:ok, pid, port} ->
        log.("[autobahn-server] echo upstream listening on 127.0.0.1:#{port}")

        try do
          fun.(port)
        after
          EchoWsUpstream.stop(pid)
        end

      {:error, reason} ->
        {:error, "could not start the WebSocket echo upstream: #{inspect(reason)}"}
    end
  end

  # Client role: the fuzzer itself is the upstream, published on loopback
  # only. The site is created once against a fixed port; the CONTAINER is
  # started and stopped per slice by `execute/5`, because each slice needs
  # its own case list and its own report directory.
  defp with_upstream(:client, opts, _image, paths, log, fun) do
    port = Keyword.get(opts, :fuzzingserver_port, @fuzzingserver_port)

    with :ok <- claim_port(port, paths.stamp, log), do: fun.(port)
  end

  # `--rm` only fires when a container EXITS, so a run whose BEAM is killed
  # mid-slice leaves its fuzzingserver running and holding the published
  # port — and then every later client run refuses to start. Observed
  # 2026-08-25: the scheduled sweep died on a container from the previous
  # afternoon, up for twelve hours, and the suite had been unmeasurable
  # ever since (CONFORMANCE_FINDINGS.md F32).
  #
  # Reap what is provably not ours and try again. The container name
  # carries the run's own stamp, so the filter can only ever match a
  # DIFFERENT run's leftovers — never a container this run started, which
  # is why the guard is the stamp and not an age. It would take a second
  # client run in parallel to lose anything, and two conformance suites at
  # once already fight over tenant settings.
  defp claim_port(port, stamp, log) do
    case port_free(port) do
      :ok ->
        :ok

      {:error, _} = refusal ->
        case stale_fuzzingservers(stamp) do
          [] ->
            refusal

          names ->
            log.(
              "[autobahn-client] :#{port} held by leftover container(s) from an earlier run — " <>
                "removing #{Enum.join(names, ", ")}"
            )

            Enum.each(names, &System.cmd("docker", ["rm", "-f", &1], stderr_to_stdout: true))
            await_port_free(port, 10_000)
        end
    end
  end

  # RUNNING only. An exited leftover holds no port, so reaping it cannot free
  # one — but `-a` listed it anyway, which sent the "something else owns this
  # port" case down the reap branch: it would `rm -f` a container that was
  # never the cause, wait the full 10s for a port that nobody was going to
  # release, and then refuse with the same message it started with.
  defp stale_fuzzingservers(stamp) do
    args = [
      "ps",
      "--filter",
      "status=running",
      "--filter",
      "name=^alternera-autobahn-fuzzingserver-",
      "--format",
      "{{.Names}}"
    ]

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.reject(&String.contains?(&1, stamp))

      _ ->
        []
    end
  end

  defp port_free(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)

        {:error,
         "127.0.0.1:#{port} is already in use — a leftover fuzzingserver container? " <>
           "(docker ps), or set CONFORMANCE_FUZZINGSERVER_PORT"}

      {:error, _} ->
        :ok
    end
  end

  # Between slices the previous container's published port takes a moment
  # to be released; that is expected, not a conflict.
  defp await_port_free(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_port_free(port, deadline)
  end

  defp do_await_port_free(port, deadline) do
    case port_free(port) do
      :ok ->
        :ok

      {:error, _} = error ->
        if System.monotonic_time(:millisecond) >= deadline do
          error
        else
          Process.sleep(250)
          do_await_port_free(port, deadline)
        end
    end
  end

  defp start_fuzzingserver(image, container, paths, port, log, spec_name) do
    args =
      [
        "run",
        "-d",
        "--rm",
        "--name",
        container,
        "-p",
        "127.0.0.1:#{port}:#{port}",
        "-v",
        "#{AlterneraProxy.Conformance.docker_mount_path(paths.config)}:/config",
        "-v",
        "#{AlterneraProxy.Conformance.docker_mount_path(paths.reports)}:/reports",
        image,
        "wstest",
        "--mode",
        "fuzzingserver",
        "--spec",
        "/config/#{spec_name}"
      ]

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {_output, 0} ->
        log.("[autobahn-client] fuzzingserver container #{container} listening on :#{port}")
        :ok

      {output, status} ->
        {:error, "could not start the fuzzingserver container (#{status}): #{brief(output)}"}
    end
  end

  defp await_port(port, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_port(port, deadline)
  end

  defp do_await_port(port, deadline) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 1_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok

      {:error, reason} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error,
           "the fuzzingserver container never accepted on 127.0.0.1:#{port} " <>
             "(#{inspect(reason)}) — check `docker logs` for the container"}
        else
          Process.sleep(250)
          do_await_port(port, deadline)
        end
    end
  end

  defp stop_container(container, log) do
    case System.cmd("docker", ["rm", "-f", container], stderr_to_stdout: true) do
      {_output, 0} -> log.("[autobahn] removed container #{container}")
      {_output, _status} -> :ok
    end
  end

  defp container_name(kind, stamp) do
    "alternera-autobahn-#{kind}-#{stamp}-#{System.unique_integer([:positive])}"
  end

  # ── Execution ────────────────────────────────────────────────────────

  defp execute(:server, opts, image, paths, log) do
    suite = suite_id(:server)
    container = container_name("fuzzingclient", paths.stamp)

    with :ok <- write_fuzzingclient_spec(opts, paths) do
      log.("[#{suite}] runner=docker #{image} target=#{target_url(opts)}")
      log.("[#{suite}] #{scope_description(opts)}; every case is printed as it completes")

      args =
        docker_run_args(container, image, paths) ++
          ["wstest", "--mode", "fuzzingclient", "--spec", "/config/fuzzingclient.json"]

      {output, status} = run_docker(args, container, timeout_ms(opts), log)

      case collect_cases(paths.reports, output, status, suite, log, paths.log) do
        {:ok, cases, out} -> {:ok, cases, out, %{}}
        {:error, _} = error -> error
      end
    end
  end

  # The client role runs in SLICES, and that is not an optimisation.
  #
  # The fuzzingserver only writes its master report when the testee reaches
  # `/updateReports`, i.e. after the LAST case — so a testee that dies at
  # case 264 of 517 discards all 264. In practice it does die: two of three
  # full runs on Docker Desktop ended with `User timeout caused connection
  # failure` connecting to the proxy, with no listen-queue overflow and
  # nothing logged proxy-side, i.e. the connection never arrived. Running
  # one fuzzingserver per slice makes that cost ONE slice, which can then be
  # re-run on its own with `--cases`.
  defp execute(:client, opts, image, paths, log) do
    suite = suite_id(:client)
    port = Keyword.get(opts, :fuzzingserver_port, @fuzzingserver_port)
    slices = slices(opts)

    log.("[#{suite}] runner=docker #{image} target=#{target_url(opts)}")

    log.(
      "[#{suite}] #{scope_description(opts)}, driven by wstest's reference client " <>
        "in #{length(slices)} slice(s): #{Enum.join(slices, " ")}"
    )

    slices
    |> Enum.with_index(1)
    |> Enum.map(fn {slice, index} ->
      run_slice(slice, index, opts, image, paths, log, port, suite, length(slices))
    end)
    |> merge_slices(suite, log, paths.log)
  end

  # One slice: its own spec, its own fuzzingserver, its own report dir, its
  # own testee. A slice that fails is reported and the rest still run.
  defp run_slice(slice, index, opts, image, paths, log, port, suite, total) do
    server = container_name("fuzzingserver-#{index}", paths.stamp)
    testee = container_name("testeeclient-#{index}", paths.stamp)
    spec_name = "fuzzingserver-#{index}.json"
    outdir = Path.join([paths.reports, "slice-#{index}", "clients"])
    container_outdir = "/reports/slice-#{index}/clients"

    log.("[#{suite}] slice #{index}/#{total}: #{slice}")

    result =
      with :ok <- await_port_free(port, @fuzzingserver_ready_timeout_ms),
           :ok <-
             write_spec(
               Path.join(paths.config, spec_name),
               fuzzingserver_spec(opts, port, [slice], container_outdir)
             ),
           :ok <- start_fuzzingserver(image, server, paths, port, log, spec_name),
           :ok <- await_port(port, @fuzzingserver_ready_timeout_ms) do
        try do
          run_testee(testee, opts, image, paths, log, outdir, suite)
        after
          stop_container(server, log)
        end
      else
        {:error, reason} ->
          stop_container(server, log)
          {:error, reason, ""}
      end

    case result do
      {:ok, cases, output} ->
        log.("[#{suite}] slice #{index}/#{total} (#{slice}): #{length(cases)} case(s)")
        {slice, {:ok, cases}, output}

      {:error, reason, output} ->
        log.("[#{suite}] slice #{index}/#{total} (#{slice}) FAILED: #{reason}")
        {slice, {:error, reason}, output}
    end
  end

  defp run_testee(testee, opts, image, paths, log, outdir, suite) do
    args =
      docker_run_args(testee, image, paths) ++
        ["wstest", "--mode", "testeeclient", "-w", target_url(opts)]

    {output, status} = run_docker(args, testee, timeout_ms(opts), log)

    # The fuzzingserver writes its master report when the testee calls
    # /updateReports, which races the testee's own exit by a hair.
    _ = await_file(Path.join(outdir, "index.json"), @report_settle_timeout_ms)

    # A slice whose pattern matches nothing is empty, not broken — only a
    # MISSING index.json means something went wrong.
    case collect_cases(outdir, output, status, suite, log, nil, allow_empty: true) do
      {:ok, cases, out} -> {:ok, cases, out}
      {:error, reason} -> {:error, reason, output}
    end
  end

  # Merges the slices into one case list. A partial run is still worth
  # keeping — but it must NOT be diffed against a full one, so the
  # executed slices become the run's recorded selection (see `run/1`).
  defp merge_slices(results, suite, log, log_path) do
    output = results |> Enum.map_join("\n", fn {_slice, _result, out} -> out end)
    File.write!(log_path, output)

    cases =
      results
      |> Enum.flat_map(fn
        {_slice, {:ok, cases}, _out} -> cases
        {_slice, {:error, _reason}, _out} -> []
      end)
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(&Conformance.case_sort_key(&1.id))

    {done, failed} =
      Enum.split_with(results, fn {_slice, result, _out} -> match?({:ok, _}, result) end)

    incomplete = Enum.map(failed, fn {slice, _result, _out} -> slice end)

    cond do
      cases == [] ->
        {:error,
         "every slice failed — " <>
           Enum.map_join(failed, "; ", fn {slice, {:error, reason}, _out} ->
             "#{slice}: #{reason}"
           end)}

      incomplete != [] ->
        log.(
          "[#{suite}] #{length(incomplete)} of #{length(results)} slice(s) produced no report " <>
            "(#{Enum.join(incomplete, " ")}) — re-run just those with " <>
            "--cases \"#{Enum.join(incomplete, " ")}\". This run is recorded as covering " <>
            "only the slices that completed, so it is not diffed against a full run."
        )

        {:ok, cases, output, %{executed: slice_names(done), incomplete: incomplete}}

      true ->
        {:ok, cases, output, %{executed: slice_names(done), incomplete: []}}
    end
  end

  defp slice_names(results), do: Enum.map(results, fn {slice, _result, _out} -> slice end)

  @doc false
  # What to run as one slice each. An explicit selection is sliced by the
  # patterns the operator gave; a full run is sliced by Autobahn's own case
  # families. 8.* and 11.* do not exist in the suite today and simply come
  # back empty — cheaper than silently under-covering if they ever appear.
  def slices(opts) do
    case Keyword.get(opts, :cases, []) do
      [] -> @default_slices
      ["*"] -> @default_slices
      patterns -> patterns
    end
  end

  @doc false
  def docker_run_args(container, image, paths) do
    host_gateway =
      case :os.type() do
        {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
        _ -> []
      end

    # wstest is Python; without this its stdout is block-buffered through
    # the docker pipe and a long case family looks wedged for minutes
    # while it is in fact working.
    ["run", "--rm", "--name", container, "-e", "PYTHONUNBUFFERED=1"] ++
      [
        "-v",
        "#{AlterneraProxy.Conformance.docker_mount_path(paths.config)}:/config",
        "-v",
        "#{AlterneraProxy.Conformance.docker_mount_path(paths.reports)}:/reports"
      ] ++
      host_gateway ++ [image]
  end

  @doc false
  def target_url(opts) do
    "ws://#{@docker_hostname}:#{Keyword.fetch!(opts, :reverse_http_port)}"
  end

  defp timeout_ms(opts), do: Keyword.get(opts, :timeout_ms) || @default_timeout_ms

  defp scope_description(opts) do
    case {Keyword.get(opts, :cases, []), Keyword.get(opts, :exclude_cases, [])} do
      {[], []} -> "the full suite (~500 cases, expect tens of minutes)"
      {[], exclude} -> "the full suite except #{Enum.join(exclude, " ")}"
      {cases, []} -> "cases #{Enum.join(cases, " ")}"
      {cases, exclude} -> "cases #{Enum.join(cases, " ")} except #{Enum.join(exclude, " ")}"
    end
  end

  defp write_fuzzingclient_spec(opts, paths) do
    write_spec(Path.join(paths.config, "fuzzingclient.json"), fuzzingclient_spec(opts))
  end

  @doc false
  # `-w` only applies when the spec carries no "servers" (wstest.py), so
  # the server entry goes in the spec and the agent name is ours rather
  # than whatever the peer's Server: header happens to say.
  def fuzzingclient_spec(opts) do
    %{
      "outdir" => "/reports",
      "servers" => [%{"agent" => "AlterneraProxy", "url" => target_url(opts)}],
      "cases" => case_patterns(opts),
      "exclude-cases" => Keyword.get(opts, :exclude_cases, []),
      "exclude-agent-cases" => %{}
    }
  end

  @doc false
  def fuzzingserver_spec(opts, port, cases \\ nil, outdir \\ "/reports/clients") do
    %{
      "url" => "ws://127.0.0.1:#{port}",
      "outdir" => outdir,
      "cases" => cases || case_patterns(opts),
      "exclude-cases" => Keyword.get(opts, :exclude_cases, []),
      "exclude-agent-cases" => %{}
    }
  end

  defp write_spec(path, spec) do
    case File.write(path, Jason.encode!(spec, pretty: true)) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "could not write the wstest spec to #{path}: #{:file.format_error(reason)}"}
    end
  end

  @doc false
  def case_patterns(opts) do
    case Keyword.get(opts, :cases, []) do
      [] -> ["*"]
      patterns -> patterns
    end
  end

  # ── Report collection ────────────────────────────────────────────────

  # ── Waived cases ────────────────────────────────────────────────────────
  #
  # The register is `AlterneraProxy.Conformance.Waivers` — what qualifies, the
  # long-form reasons, and the deliberate reds that are pointedly NOT waived.
  # Applied once, after the slices are merged, so a waived case is counted the
  # same way whether the run was sliced or not.
  defp waive(cases, suite, log) do
    waivers = Waivers.for_suite(suite)

    if waivers == %{} do
      cases
    else
      Enum.map(cases, fn c ->
        case Map.fetch(waivers, c.id) do
          {:ok, reason} when c.status != :skip ->
            log.("[#{suite}] #{c.id} waived: #{reason}")
            %{c | status: :skip, detail: reason}

          _ ->
            c
        end
      end)
    end
  end

  defp collect_cases(outdir, output, status, suite, log, log_path, opts \\ []) do
    index = Path.join(outdir, "index.json")
    allow_empty? = Keyword.get(opts, :allow_empty, false)

    if File.exists?(index) do
      case AutobahnReport.parse(File.read!(index), describe: describer(outdir)) do
        {:ok, []} when allow_empty? ->
          {:ok, [], output}

        # A slice pattern that matches nothing leaves the agent out of the
        # report entirely; that is empty, not broken.
        {:error, "index.json contains no agents" <> _} when allow_empty? ->
          {:ok, [], output}

        {:ok, []} ->
          maybe_write_log(log_path, output)
          {:error, "wstest wrote an index.json with no cases (exit #{inspect(status)})"}

        {:ok, cases} ->
          summary = AutobahnReport.summary(cases)

          log.(
            "[#{suite}] #{summary.total} cases: #{summary.passed} passed, " <>
              "#{summary.failed} failed, #{summary.skipped} skipped"
          )

          if status != 0 do
            log.(
              "[#{suite}] note: wstest exited #{inspect(status)} but wrote a usable report; " <>
                "the cases below are what it managed to run"
            )
          end

          {:ok, cases, output}

        {:error, reason} ->
          maybe_write_log(log_path, output)
          {:error, "could not read #{index}: #{reason}"}
      end
    else
      # The console output is the only evidence left, and the caller's
      # error path never gets `output` — write it here or the message
      # below points at a file that does not exist. wstest explains itself
      # on its last line ("Connection to ws://… failed (User timeout …)"),
      # so quote that rather than guessing on the operator's behalf.
      maybe_write_log(log_path, output)

      {:error,
       "wstest produced no index.json (exit #{inspect(status)})#{progress_hint(output)}" <>
         log_pointer(log_path)}
    end
  end

  # A slice passes `nil`: its console output is folded into the run's single
  # `.log` artifact by `merge_slices/4`, so it must not write it itself.
  defp maybe_write_log(nil, _output), do: :ok
  defp maybe_write_log(log_path, output), do: File.write!(log_path, output)

  defp log_pointer(nil), do: ""
  defp log_pointer(log_path), do: " — its console output is in #{log_path}"

  # How far it got, and what it said as it died. For the client role a
  # report is only written when the testee reaches /updateReports, so a
  # failure at case 300 of 517 discards all 300 — the count is the
  # difference between "never started" and "died most of the way in".
  @doc false
  def progress_hint(output) do
    completed = length(Regex.scan(~r/^Running test case /m, output))

    last_line =
      output
      |> String.split("\n", trim: true)
      |> Enum.reverse()
      |> Enum.find(&(String.trim(&1) != "" and not String.starts_with?(&1, "Running test case")))

    [
      if(completed > 0, do: " after #{completed} case(s)"),
      if(last_line, do: "; wstest last said: #{String.trim(last_line)}")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join()
  end

  # Per-case prose descriptions live in the per-case report files next to
  # index.json; they are HTML fragments.
  defp describer(outdir) do
    fn reportfile ->
      # The name comes from wstest's index.json; only a bare file name in
      # outdir is followed.
      with true <- is_binary(reportfile) and Path.basename(reportfile) == reportfile,
           {:ok, content} <- File.read(Path.join(outdir, reportfile)),
           {:ok, %{"description" => description}} when is_binary(description) <-
             Jason.decode(content) do
        clean_description(description)
      else
        _ -> nil
      end
    end
  end

  @doc false
  def clean_description(description) do
    description
    |> String.replace(~r/<[^>]*>/, " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.slice(0, 200)
  end

  defp await_file(path, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await_file(path, deadline)
  end

  defp do_await_file(path, deadline) do
    cond do
      File.exists?(path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        Process.sleep(250)
        do_await_file(path, deadline)
    end
  end

  # ── Docker execution with streaming output and a hard timeout ────────

  # `System.cmd/3` would hold ~40 minutes of output in silence; the suite
  # prints a line per case and an operator watching a run needs to see
  # them. A named container also means a timeout can actually kill the
  # work — closing the port alone would leave the container running.
  defp run_docker(args, container, timeout_ms, log) do
    docker = System.find_executable("docker")

    port =
      Port.open({:spawn_executable, docker}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :hide,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout_ms

    stream_docker(
      port,
      %{container: container, deadline: deadline, timeout_ms: timeout_ms},
      log,
      [],
      ""
    )
  end

  defp stream_docker(port, run, log, acc, buffer) do
    remaining = max(run.deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        {lines, rest} = split_lines(buffer <> data)
        Enum.each(lines, log)
        stream_docker(port, run, log, [data | acc], rest)

      {^port, {:exit_status, status}} ->
        if buffer != "", do: log.(buffer)
        {collected(acc), status}
    after
      remaining ->
        log.(
          "[autobahn] timed out after #{div(run.timeout_ms, 60_000)} min — killing the container"
        )

        System.cmd("docker", ["kill", run.container], stderr_to_stdout: true)
        close_port(port)
        {collected(acc), :timeout}
    end
  end

  defp collected(acc), do: acc |> Enum.reverse() |> Enum.join()

  @doc false
  def split_lines(data) do
    parts = String.split(data, "\n")
    {complete, [rest]} = Enum.split(parts, -1)
    {complete, rest}
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp case_to_json(c) do
    %{
      "id" => c.id,
      "section" => c.section,
      "title" => c.title,
      "status" => Atom.to_string(c.status),
      "detail" => c.detail,
      "duration_ms" => c.duration_ms
    }
  end

  defp brief(output), do: String.slice(output, 0, 300)

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
