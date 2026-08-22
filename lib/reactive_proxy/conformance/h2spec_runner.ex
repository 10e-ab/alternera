defmodule ReactiveProxy.Conformance.H2specRunner do
  @moduledoc """
  Runs the h2spec HTTP/2 conformance suite (RFC 7540 + RFC 7541,
  https://github.com/summerwind/h2spec) against a LIVE proxy's TLS reverse
  listener and produces the report described in `ReactiveProxy.Conformance`.

  Topology:

      h2spec ──TLS+ALPN h2──► reverse listener :8443 (site "localhost")
             ◄────────────────        │ H2→H1 bridge
                                      ▼
                             OkUpstream (Bandit, 127.0.0.1:<ephemeral>)

  Why the reverse listener and not the forward port: h2spec derives
  `:authority` from the host it connects to, so on the forward proxy port
  every request would target the proxy itself. The reverse listener routes
  by SNI/authority to a site created for the run, whose upstream is the
  in-process Bandit server. The plain reverse listener has no h2c
  prior-knowledge path, so TLS is the only target. Because the proxy dials
  the upstream back on 127.0.0.1, this only works against a LOCAL target.

  Runner resolution: `opts[:h2spec]` (explicit binary) → `h2spec` on PATH
  (`brew install h2spec`; the runner bundle bakes it in) →
  `docker run summerwind/h2spec`. The docker runner reaches the host as
  `host.docker.internal`, so the site carries both hostnames and the
  certificate both SANs.

  Fixtures are created through the target's JSON:API (so the SERVING node
  refreshes its SiteCache synchronously) and torn down in reverse order
  (site → certificate → upstream → tenant flag) in an `after` block, so a
  crash mid-run still cleans up.

  h2spec only writes its JUnit report once the entire suite finishes, so
  there is no partial-result path: a run that aborts part-way (h2spec exits
  non-zero, most often a dial timeout to the host gateway) discards every
  case it had already completed, and this module reports the run as
  `status: "error"` with an empty `cases` list. The console output is kept
  as the `.log` artifact so the completed cases can still be read by eye.
  See "When a run aborts" in `docs/CONFORMANCE_TESTING.md`.

  This module runs in the RUNNER's BEAM (`mix run --no-start`, see
  `conformance/suites/h2spec.exs`), not in the proxy's.
  """

  alias ReactiveProxy.Conformance.Fixtures
  alias ReactiveProxy.Conformance.H2specJunit
  alias ReactiveProxy.Conformance.OkUpstream

  require Logger

  @suite "h2spec"
  @local_hostname "localhost"
  @docker_hostname "host.docker.internal"
  @hostnames [@local_hostname, @docker_hostname]
  @docker_image "summerwind/h2spec"

  # Per-case h2spec timeout (seconds). Several cases pass only when the
  # server sends NOTHING, so every one of those costs a full timeout.
  @default_case_timeout_s 3

  @type opts :: [
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_tls_port: pos_integer(),
          reports_dir: Path.t(),
          h2spec: String.t() | nil,
          sections: [String.t()],
          case_timeout_s: pos_integer(),
          log: (String.t() -> any())
        ]

  @doc """
  Runs the suite. Returns `{:ok, report}` when h2spec executed (regardless
  of how many cases failed) and `{:error, reason}` when it could not run
  (no runner, fixtures refused, listener unreachable). In both cases the
  JSON report is written to `opts[:reports_dir]`; on error it carries
  `"status" => "error"` so the Observatory run is marked `:error`, not
  `:failed`.
  """
  @spec run(opts()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Keyword.get(opts, :log, &IO.puts/1)
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)

    paths = %{
      json: Path.join(reports_dir, "conformance_#{@suite}_#{stamp}.json"),
      junit: Path.join(reports_dir, "conformance_#{@suite}_#{stamp}.xml"),
      log: Path.join(reports_dir, "conformance_#{@suite}_#{stamp}.log")
    }

    base = %{
      "schema" => 1,
      "suite" => @suite,
      "started_at" => DateTime.to_iso8601(started_at),
      "artifacts" => %{"junit" => paths.junit, "log" => paths.log}
    }

    result =
      with {:ok, runner} <- resolve_runner(Keyword.get(opts, :h2spec)),
           :ok <- check_listener(opts),
           {:ok, cases, runner_desc, output} <- with_fixtures(opts, runner, paths, log) do
        File.write!(paths.log, output)
        summary = H2specJunit.summary(cases)

        report =
          Map.merge(base, %{
            "status" => "completed",
            "error" => nil,
            "runner" => runner_desc,
            "target" => %{
              "host" => target_hostname(runner),
              "port" => Keyword.fetch!(opts, :reverse_tls_port)
            },
            "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "total" => summary.total,
            "passed" => summary.passed,
            "failed" => summary.failed,
            "skipped" => summary.skipped,
            "cases" => Enum.map(cases, &case_to_json/1)
          })

        {:ok, report}
      else
        {:error, reason} ->
          message = to_message(reason)
          Logger.error("[Conformance.h2spec] #{message}")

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

    case result do
      {:ok, report} ->
        File.write!(paths.json, Jason.encode!(report, pretty: true))
        log.("[h2spec] report written to #{paths.json}")
        {:ok, Map.put(report, "report_path", paths.json)}

      {:error, message, report} ->
        File.write!(paths.json, Jason.encode!(report, pretty: true))
        log.("[h2spec] ERROR: #{message}")
        log.("[h2spec] report written to #{paths.json}")
        {:error, message}
    end
  end

  # ── Runner resolution ────────────────────────────────────────────────

  @doc false
  def resolve_runner(explicit) do
    cond do
      is_binary(explicit) and explicit != "" ->
        {:ok, {:binary, explicit}}

      path = System.find_executable("h2spec") ->
        {:ok, {:binary, path}}

      System.find_executable("docker") ->
        {:ok, {:docker, @docker_image}}

      true ->
        {:error,
         "no h2spec runner: install h2spec (brew install h2spec), set H2SPEC=/path, or have docker"}
    end
  end

  defp runner_description({:binary, path}), do: path
  defp runner_description({:docker, image}), do: "docker #{image}"

  defp target_hostname({:binary, _}), do: @local_hostname
  defp target_hostname({:docker, _}), do: @docker_hostname

  # ── Preflight ────────────────────────────────────────────────────────

  defp check_listener(opts) do
    port = Keyword.fetch!(opts, :reverse_tls_port)

    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :ok

      {:error, reason} ->
        {:error,
         "reverse TLS listener not reachable on 127.0.0.1:#{port} (#{inspect(reason)}) — " <>
           "start the target with REVERSE_PROXY_ENABLED=true or set CONFORMANCE_REVERSE_TLS_PORT"}
    end
  end

  # ── Fixtures ─────────────────────────────────────────────────────────

  defp with_fixtures(opts, runner, paths, log) do
    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: @suite
      )

    # Each fixture's teardown sits in the `after` of the scope that created
    # it, so a crash anywhere still unwinds site → certificate → upstream →
    # tenant flag (the certificate can't be deleted while the site holds it).
    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      with {:ok, upstream_pid, upstream_port} <- start_upstream(log) do
        try do
          Fixtures.with_certificate(api, log, @hostnames, fn cert_id ->
            attributes = %{
              upstream_scheme: "http",
              upstream_host: "127.0.0.1",
              upstream_port: upstream_port,
              server_certificate_id: cert_id
            }

            Fixtures.with_site(api, log, @hostnames, attributes, fn _site_id ->
              # SiteCache refresh is synchronous with the write on the
              # serving node; small settle margin for good measure.
              Process.sleep(300)
              execute(opts, runner, paths, log)
            end)
          end)
        after
          OkUpstream.stop(upstream_pid)
        end
      end
    end)
  end

  defp start_upstream(log) do
    case OkUpstream.start_link() do
      {:ok, pid, port} ->
        log.("[#{@suite}] OK upstream listening on 127.0.0.1:#{port}")
        {:ok, pid, port}

      {:error, reason} ->
        {:error, "could not start the OK upstream: #{inspect(reason)}"}
    end
  end

  # ── Execution ────────────────────────────────────────────────────────

  defp execute(opts, runner, paths, log) do
    hostname = target_hostname(runner)
    port = Keyword.fetch!(opts, :reverse_tls_port)
    log.("[h2spec] runner=#{runner_description(runner)} target=#{hostname}:#{port}")

    {output, exit_status} = run_h2spec(runner, opts, hostname, paths.junit)

    cases = if File.exists?(paths.junit), do: H2specJunit.parse(File.read!(paths.junit)), else: []

    if cases == [] do
      File.write!(paths.log, output)

      {:error,
       "h2spec produced no usable JUnit report (exit #{exit_status}) — could it reach " <>
         "#{hostname}:#{port}? See #{paths.log}"}
    else
      s = H2specJunit.summary(cases)

      log.(
        "[h2spec] #{s.total} cases: #{s.passed} passed, #{s.failed} failed, #{s.skipped} skipped"
      )

      {:ok, cases, runner_description(runner), output}
    end
  end

  defp h2spec_args(opts, hostname, junit_path_for_runner) do
    [
      "-h",
      hostname,
      "-p",
      Integer.to_string(Keyword.fetch!(opts, :reverse_tls_port)),
      "-tk",
      "--strict",
      "-o",
      Integer.to_string(Keyword.get(opts, :case_timeout_s, @default_case_timeout_s)),
      "-j",
      junit_path_for_runner
    ] ++ Keyword.get(opts, :sections, [])
  end

  defp run_h2spec({:binary, path}, opts, hostname, junit_path) do
    System.cmd(path, h2spec_args(opts, hostname, junit_path), stderr_to_stdout: true)
  end

  defp run_h2spec({:docker, image}, opts, hostname, junit_path) do
    host_gateway =
      case :os.type() do
        {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
        _ -> []
      end

    mount_dir = Path.dirname(junit_path)
    in_container = "/reports/#{Path.basename(junit_path)}"

    System.cmd(
      "docker",
      ["run", "--rm", "-v", "#{mount_dir}:/reports"] ++
        host_gateway ++ [image | h2spec_args(opts, hostname, in_container)],
      stderr_to_stdout: true
    )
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

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
