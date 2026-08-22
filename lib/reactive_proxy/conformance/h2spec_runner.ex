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

  alias ReactiveProxy.Conformance.H2specJunit
  alias ReactiveProxy.Conformance.OkUpstream
  alias X509.Certificate.Extension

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
    api = %{
      base: Keyword.fetch!(opts, :api_base_url) <> "/api/json",
      key: Keyword.fetch!(opts, :api_key),
      tenant_id: Keyword.fetch!(opts, :tenant_id)
    }

    # Each fixture's teardown sits in the `after` of the scope that created
    # it, so a crash anywhere still unwinds site → certificate → upstream →
    # tenant flag (the certificate can't be deleted while the site holds it).
    with {:ok, original_enabled} <- enable_reverse_proxy(api, log) do
      try do
        with {:ok, upstream_pid, upstream_port} <- start_upstream(log) do
          try do
            with_certificate(api, log, fn cert_id ->
              with_site(api, cert_id, upstream_port, log, fn _site_id ->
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
      after
        restore_reverse_proxy(api, original_enabled, log)
      end
    end
  end

  defp with_certificate(api, log, fun) do
    with {:ok, cert_id} <- upload_certificate(api, log) do
      try do
        fun.(cert_id)
      after
        delete_resource(
          api,
          "/tenants/#{api.tenant_id}/server-certificates/#{cert_id}",
          "certificate",
          log
        )
      end
    end
  end

  defp with_site(api, cert_id, upstream_port, log, fun) do
    with {:ok, site_id} <- create_site(api, cert_id, upstream_port, log) do
      try do
        fun.(site_id)
      after
        delete_resource(api, "/tenants/#{api.tenant_id}/reverse-sites/#{site_id}", "site", log)
      end
    end
  end

  defp json_api_headers(api) do
    [
      {"authorization", "Bearer #{api.key}"},
      {"accept", "application/vnd.api+json"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp json_api(api, method, path, body \\ nil) do
    request =
      Req.new(
        url: api.base <> path,
        method: method,
        headers: json_api_headers(api),
        receive_timeout: 15_000,
        retry: false
      )

    request = if body, do: Req.merge(request, json: body), else: request

    case Req.request(request) do
      {:ok, %{status: status, body: resp_body}} -> {:ok, status, resp_body}
      {:error, error} -> {:error, "JSON:API #{method} #{path} failed: #{inspect(error)}"}
    end
  end

  # Error bodies can be whole Plug.Debugger pages (dev) — keep messages
  # readable in run history.
  defp brief(body) when is_binary(body), do: String.slice(body, 0, 300)
  defp brief(body), do: body |> inspect() |> String.slice(0, 300)

  # Flipping reverse_proxy_enabled on is also the license probe.
  defp enable_reverse_proxy(api, log) do
    case json_api(api, :get, "/tenants/#{api.tenant_id}") do
      {:ok, 200, body} ->
        if get_in(body, ["data", "attributes", "reverse_proxy_enabled"]) == true do
          {:ok, true}
        else
          turn_on_reverse_proxy(api, log)
        end

      {:ok, status, resp} ->
        {:error, "could not read tenant: #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  defp turn_on_reverse_proxy(api, log) do
    case set_reverse_proxy(api, true) do
      {:ok, 200, _} ->
        log.("[h2spec] enabled reverse_proxy on tenant #{api.tenant_id} for this run")
        {:ok, false}

      {:ok, status, resp} ->
        if brief(resp) =~ ~r/licens/i do
          {:error,
           "reverse proxy is not licensed on the target (PATCH reverse-proxy -> #{status})"}
        else
          {:error, "could not enable reverse proxy on the tenant: #{status} #{brief(resp)}"}
        end

      {:error, _} = error ->
        error
    end
  end

  defp set_reverse_proxy(api, enabled?) do
    json_api(api, :patch, "/tenants/#{api.tenant_id}/reverse-proxy", %{
      data: %{
        type: "tenant",
        id: api.tenant_id,
        attributes: %{reverse_proxy_enabled: enabled?}
      }
    })
  end

  defp restore_reverse_proxy(_api, true, _log), do: :ok

  defp restore_reverse_proxy(api, false, log) do
    case set_reverse_proxy(api, false) do
      {:ok, 200, _} ->
        log.("[h2spec] restored reverse_proxy_enabled=false on tenant #{api.tenant_id}")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.h2spec] failed to restore reverse_proxy_enabled=false: #{status} #{brief(resp)}"
        )

      {:error, message} ->
        Logger.error("[Conformance.h2spec] failed to restore reverse_proxy_enabled: #{message}")
    end
  end

  defp start_upstream(log) do
    case OkUpstream.start_link() do
      {:ok, pid, port} ->
        log.("[h2spec] OK upstream listening on 127.0.0.1:#{port}")
        {:ok, pid, port}

      {:error, reason} ->
        {:error, "could not start the OK upstream: #{inspect(reason)}"}
    end
  end

  defp upload_certificate(api, log) do
    material = generate_self_signed_cert(@hostnames)

    body = %{
      data: %{
        type: "server_certificate",
        attributes: %{
          name: "conformance-h2spec-#{System.unique_integer([:positive])}",
          cert_pem: material.cert_pem,
          key_pem: material.key_pem
        }
      }
    }

    case json_api(api, :post, "/tenants/#{api.tenant_id}/server-certificates", body) do
      {:ok, 201, resp} ->
        id = resp["data"]["id"]
        log.("[h2spec] uploaded server certificate #{id}")
        {:ok, id}

      {:ok, status, resp} ->
        {:error, "server-certificate upload failed: #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  defp create_site(api, cert_id, upstream_port, log) do
    body = %{
      data: %{
        type: "reverse_site",
        attributes: %{
          name: "conformance-h2spec-#{System.unique_integer([:positive])}",
          hostnames: @hostnames,
          upstream_scheme: "http",
          upstream_host: "127.0.0.1",
          upstream_port: upstream_port,
          server_certificate_id: cert_id
        }
      }
    }

    case json_api(api, :post, "/tenants/#{api.tenant_id}/reverse-sites", body) do
      {:ok, 201, resp} ->
        id = resp["data"]["id"]
        log.("[h2spec] created reverse site #{id} for #{Enum.join(@hostnames, ", ")}")
        {:ok, id}

      {:ok, status, resp} ->
        {:error,
         "reverse-site create failed (a leaked #{inspect(@hostnames)} site from an earlier " <>
           "run? hostnames are globally unique): #{status} #{brief(resp)}"}

      {:error, _} = error ->
        error
    end
  end

  defp delete_resource(api, path, what, log) do
    case json_api(api, :delete, path) do
      {:ok, status, _} when status in [200, 204, 404] ->
        log.("[h2spec] deleted #{what}")

      {:ok, status, resp} ->
        Logger.error(
          "[Conformance.h2spec] failed to delete #{what} #{path}: #{status} #{brief(resp)}"
        )

      {:error, message} ->
        Logger.error("[Conformance.h2spec] failed to delete #{what} #{path}: #{message}")
    end
  end

  defp generate_self_signed_cert(hostnames) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{hd(hostnames)}",
        template: :server,
        extensions: [subject_alt_name: Extension.subject_alt_name(hostnames)]
      )

    %{cert_pem: X509.Certificate.to_pem(cert), key_pem: X509.PrivateKey.to_pem(key)}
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
