defmodule AlterneraProxy.Conformance.H2specRunner do
  @moduledoc """
  Runs the h2spec HTTP/2 conformance suite (RFC 7540 + RFC 7541,
  https://github.com/summerwind/h2spec) against a LIVE proxy and produces
  the report described in `AlterneraProxy.Conformance`.

  Two doors, two suites, one runner:

      listener: :reverse   h2spec ──TLS+ALPN h2──► reverse listener :8443 ──► OkUpstream
      listener: :forward   h2spec ──h2c──► relay ──► proxy port :8888 ──────► ProbeUpstream

  The same 147 assertions at both. The reverse run measures
  `ReverseProxy.Ingress` → `H2HolderCodec`; the forward run measures
  `HttpProxyServer.handle_http2_connection/4` →
  `Http2Handler.attempt_streaming_forward/4` — the **peek loop**, a second
  minimal H2 endpoint the reverse door does not have — and only then the
  same codec. The diff between the two baselines is therefore the peek
  stage, which is the reason the forward suite exists. See
  `docs/H2SPEC_FORWARD_PLAN.md`.

  Both plain h2c, h2c inside the TLS leg and the CONNECT-MITM inner H2 go
  through that same entry, so what this suite finds applies to all three.

  ## Why the two doors need different topologies

  The reverse door routes by SNI/authority to a site created for the run,
  whose upstream is an in-process Bandit server; TLS is the only target
  because the plain reverse listener has no h2c prior-knowledge path.

  A forward proxy **dials `:authority`**, and h2spec derives `:authority`
  from the host it was pointed at (`-h`, its only host flag). Point it at a
  relay and the proxy dials the relay: a loop. The way out is the probe
  suite's **split-horizon naming** — one name, one port, two addresses:

      h2spec (container) ─► NAME:P ─(--add-host NAME:<gateway>)─► host:P  LoopbackRelay
                                                                    └─► :8888 from 127.0.0.3
      proxy: :authority NAME:P ─► /etc/hosts 127.0.0.5 ───────────► 127.0.0.5:P  ProbeUpstream

  where NAME is `http11probe` by default — the probe suite's name, reused
  deliberately: a second name would need a second `/etc/hosts` line, a
  second SSRF allowlist entry and a proxy restart, for no measurement.

  Since h2spec has no way to separate "connect here" from "say this in
  `:authority`", the split horizon needs two resolutions of one name — so
  the NATIVE binary cannot target the forward door at all, and
  `resolve_runner/2` refuses it with that sentence rather than measuring
  the origin directly and calling it a proxy.

  ## Run validity

  h2spec's JUnit is all-or-nothing, so an aborted run is already an error.
  Three ways a run is uniformly wrong while h2spec happily writes 147
  verdicts are checked explicitly: the `H2cPreflight` exchange before the
  run (proxy down, unauthenticated source, tenant gate, a regressed
  SETTINGS ACK), the origin still being alive after it, and
  `H2specReport.validity_problems/1`'s uniform-timeout refusal.

  Fixtures are created through the target's JSON:API (so the SERVING node
  refreshes its caches synchronously) and torn down in reverse order in an
  `after` block, so a crash mid-run still cleans up.

  This module runs in the RUNNER's BEAM (`mix run --no-start`, see
  `conformance/suites/h2spec*.exs`), not in the proxy's.
  """

  alias AlterneraProxy.Conformance
  alias AlterneraProxy.Conformance.Fixtures
  alias AlterneraProxy.Conformance.H2cPreflight
  alias AlterneraProxy.Conformance.H2specJunit
  alias AlterneraProxy.Conformance.H2specReport
  alias AlterneraProxy.Conformance.LoopbackRelay
  alias AlterneraProxy.Conformance.OkUpstream
  alias AlterneraProxy.Conformance.ProbeUpstream
  alias AlterneraProxy.Conformance.Waivers
  alias AlterneraProxy.SsrfAllowlist

  require Logger

  @suites %{reverse: "h2spec-reverse", forward: "h2spec-forward"}
  @listeners Map.keys(@suites)

  @local_hostname "localhost"
  @docker_hostname "host.docker.internal"
  @hostnames [@local_hostname, @docker_hostname]
  @docker_image "summerwind/h2spec"

  # Per-case h2spec timeout (seconds). Several cases pass only when the
  # server sends NOTHING, so every one of those costs a full timeout.
  @default_case_timeout_s 3

  # The split-horizon name, shared with the Http11Probe forward suite —
  # see the moduledoc.
  @target_name "http11probe"

  # One above the probe's 18080, so the two forward suites can run back to
  # back without waiting for each other's TIME_WAIT. Must be free on BOTH
  # the relay's address and the origin's, and must not be the proxy port.
  @default_h2spec_port 18_081

  # The relay's source address: bound to the System Test tenant's
  # IP-authed proxy user by `system_test/setup_tenants.exs`.
  @default_source_ip "127.0.0.3"

  # Where the forward origin binds, so the proxy's dial for the name lands
  # on it rather than on the relay.
  @default_origin_ip "127.0.0.5"

  @type listener :: :reverse | :forward

  @type opts :: [
          listener: listener(),
          api_base_url: String.t(),
          api_key: String.t(),
          tenant_id: String.t(),
          reverse_tls_port: pos_integer(),
          proxy_host: String.t(),
          proxy_port: pos_integer(),
          h2spec_port: pos_integer(),
          target_name: String.t(),
          relay_bind: String.t(),
          source_ip: String.t(),
          origin_ip: String.t(),
          reports_dir: Path.t(),
          h2spec: String.t() | nil,
          sections: [String.t()],
          case_timeout_s: pos_integer(),
          log: (String.t() -> any())
        ]

  # What `h2spec-reverse` was called before 2026-08-23. Reports written under
  # the old id are still valid baselines — see `reverse_baseline/1`.
  @legacy_reverse_suite_id "h2spec"

  @doc "Suite id for a listener, as registered in `AlterneraProxy.Conformance`."
  @spec suite_id(listener()) :: String.t()
  def suite_id(listener \\ :reverse), do: Map.fetch!(@suites, listener)

  @doc "The listeners this runner knows."
  def listeners, do: @listeners

  @doc """
  The split-horizon name the forward suite uses at both ends: what h2spec
  dials (and therefore sends as `:authority`), and what the proxy must
  resolve to the origin.
  """
  @spec target_name(opts()) :: String.t()
  def target_name(opts \\ []), do: Keyword.get(opts, :target_name) || @target_name

  @doc "The port h2spec connects to, for `opts`' listener."
  @spec target_port(opts()) :: pos_integer()
  def target_port(opts) do
    case Keyword.fetch!(opts, :listener) do
      :reverse -> Keyword.fetch!(opts, :reverse_tls_port)
      :forward -> Keyword.fetch!(opts, :h2spec_port)
    end
  end

  defp suite(opts), do: suite_id(Keyword.fetch!(opts, :listener))
  defp tag(opts), do: "[#{suite(opts)}]"

  # ── environment ──────────────────────────────────────────────────────

  @doc """
  Builds `run/1` options from the runner environment for a listener
  (`:reverse` when only extra options are given).
  """
  @spec opts_from_env(listener() | keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(listener_or_extra \\ [])
  def opts_from_env(extra) when is_list(extra), do: opts_from_env(:reverse, extra)
  def opts_from_env(listener) when listener in @listeners, do: opts_from_env(listener, [])

  @spec opts_from_env(listener(), keyword()) :: {:ok, opts()} | {:error, String.t()}
  def opts_from_env(listener, extra) when listener in @listeners and is_list(extra) do
    with {:ok, api_key} <- env_api_key(),
         {:ok, tenant_id} <- env_tenant_id() do
      {:ok,
       Keyword.merge(
         [
           listener: listener,
           api_base_url: env_api_base_url(),
           api_key: api_key,
           tenant_id: tenant_id,
           reverse_tls_port: env_integer("CONFORMANCE_REVERSE_TLS_PORT", 8443),
           proxy_host: env("PROXY_HOST", "127.0.0.1"),
           proxy_port: env_integer("PROXY_PORT", 8888),
           h2spec_port: env_integer("H2SPEC_PORT", @default_h2spec_port),
           target_name: env("H2SPEC_TARGET_NAME", @target_name),
           relay_bind: env("H2SPEC_RELAY_BIND", ""),
           source_ip: env("H2SPEC_SOURCE_IP", @default_source_ip),
           origin_ip: env("H2SPEC_ORIGIN_IP", @default_origin_ip),
           reports_dir: env("CONFORMANCE_REPORTS_DIR", "conformance/reports"),
           h2spec: System.get_env("H2SPEC"),
           sections: env_sections(),
           case_timeout_s: env_integer("H2SPEC_CASE_TIMEOUT", @default_case_timeout_s)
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

  # `H2SPEC_SECTIONS` is h2spec's own word and predates the suite-neutral
  # `CONFORMANCE_CASES` the Observatory worker sets; the shell runner sets
  # both, and either may arrive alone.
  defp env_sections do
    "CONFORMANCE_CASES"
    |> env(env("H2SPEC_SECTIONS", ""))
    |> String.split(~r/[\s,]+/, trim: true)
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

  # ── run ──────────────────────────────────────────────────────────────

  @doc """
  Runs the suite. Returns `{:ok, report}` when h2spec executed (regardless
  of how many cases failed) and `{:error, reason}` when it could not run
  (no runner, fixtures refused, target unreachable) or the run could not be
  believed. In both cases the JSON report is written to `opts[:reports_dir]`;
  on error it carries `"status" => "error"` so the Observatory run is marked
  `:error`, not `:failed`.
  """
  @spec run(opts()) :: {:ok, map()} | {:error, String.t()}
  def run(opts) do
    log = Keyword.get(opts, :log, &IO.puts/1)
    opts = Keyword.put_new(opts, :listener, :reverse)
    suite = suite(opts)
    started_at = DateTime.utc_now()
    reports_dir = Keyword.fetch!(opts, :reports_dir)
    stamp = Calendar.strftime(started_at, "%Y%m%d_%H%M%S")
    File.mkdir_p!(reports_dir)
    paths = paths(suite, reports_dir, stamp)

    base = %{
      "schema" => 1,
      "suite" => suite,
      "started_at" => DateTime.to_iso8601(started_at),
      "selection" => selection(opts),
      "artifacts" => %{"junit" => paths.junit, "log" => paths.log}
    }

    result =
      with {:ok, runner} <- resolve_runner(Keyword.get(opts, :h2spec), opts[:listener]),
           {:ok, gateway} <- resolve_gateway(opts, runner, log),
           :ok <- check_target(opts),
           {:ok, cases, runner_desc, output} <- with_fixtures(opts, runner, gateway, paths, log),
           :ok <- check_validity(opts, cases, log) do
        File.write!(paths.log, output)
        cases = waive(cases, suite, log)
        {annotated, observations} = annotate(opts, cases, reports_dir, log)
        summary = H2specJunit.summary(annotated)

        {:ok,
         Map.merge(base, %{
           "status" => "completed",
           "error" => nil,
           "runner" => runner_desc,
           "target" => target(opts, runner, gateway),
           "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
           "total" => summary.total,
           "passed" => summary.passed,
           "failed" => summary.failed,
           "skipped" => summary.skipped,
           "observations" => observations,
           "cases" => Enum.map(annotated, &case_to_json/1)
         })}
      end

    finish(result, base, paths, log)
  end

  defp finish({:ok, report}, base, paths, log) do
    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{base["suite"]}] report written to #{paths.json}")
    {:ok, Map.put(report, "report_path", paths.json)}
  end

  defp finish({:error, reason}, base, paths, log) do
    message = to_message(reason)
    Logger.error("[Conformance.#{base["suite"]}] #{message}")

    report =
      Map.merge(base, %{
        "status" => "error",
        "error" => message,
        "finished_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "total" => 0,
        "passed" => 0,
        "failed" => 0,
        "skipped" => 0,
        "cases" => []
      })

    File.write!(paths.json, Jason.encode!(report, pretty: true))
    log.("[#{base["suite"]}] ERROR: #{message}")
    log.("[#{base["suite"]}] report written to #{paths.json}")
    {:error, message}
  end

  defp paths(suite, reports_dir, stamp) do
    %{
      suite: suite,
      json: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.json"),
      junit: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.xml"),
      log: Path.join(reports_dir, "conformance_#{suite}_#{stamp}.log")
    }
  end

  @doc false
  # h2spec selects by spec section and has no exclusion flag, so `cases` is
  # the section list and `exclude` is always empty. Recorded so the
  # run-to-run diff only compares like with like.
  def selection(opts) do
    %{"cases" => Keyword.get(opts, :sections, []), "exclude" => []}
  end

  # ── runner resolution ────────────────────────────────────────────────

  @doc """
  Which h2spec to run: an explicit binary, one on PATH (`brew install
  h2spec`; the runner bundle bakes it in), or the docker image.

  The forward door refuses the native binary — see the moduledoc.
  """
  @spec resolve_runner(String.t() | nil, listener()) ::
          {:ok, {:binary, String.t()} | {:docker, String.t()}} | {:error, String.t()}
  def resolve_runner(explicit, listener \\ :reverse) do
    case do_resolve_runner(explicit) do
      {:ok, {:binary, _path}} when listener == :forward ->
        {:error,
         "native h2spec cannot target the forward door: it has one host flag (-h), which is " <>
           "both what it connects to and what it sends as :authority, and the forward " <>
           "topology needs that name to resolve to the relay for h2spec and to the origin " <>
           "for the proxy. Unset H2SPEC and let the run use docker (#{@docker_image})"}

      other ->
        other
    end
  end

  defp do_resolve_runner(explicit) do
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

  defp target_hostname(opts, runner) do
    case Keyword.fetch!(opts, :listener) do
      :forward -> target_name(opts)
      :reverse -> reverse_hostname(runner)
    end
  end

  defp reverse_hostname({:binary, _}), do: @local_hostname
  defp reverse_hostname({:docker, _}), do: @docker_hostname

  defp target(opts, runner, gateway) do
    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        %{"host" => target_hostname(opts, runner), "port" => target_port(opts)}

      :forward ->
        %{
          "host" => target_name(opts),
          "port" => target_port(opts),
          "protocol" => "h2c",
          "via" =>
            "#{gateway} → the relay here → #{Keyword.fetch!(opts, :proxy_host)}:" <>
              "#{Keyword.fetch!(opts, :proxy_port)} from #{Keyword.fetch!(opts, :source_ip)}; " <>
              "the proxy resolves #{target_name(opts)} to #{Keyword.fetch!(opts, :origin_ip)}"
        }
    end
  end

  # `host-gateway` resolves to an IPv6 address on Docker Desktop while
  # `host.docker.internal` resolves to IPv4, so the literal alias would
  # send h2spec somewhere the relay is not listening. Ask a container what
  # the host's address actually is — the h2spec image is alpine-based and
  # has getent (verified 2026-08-23), so no second image is needed.
  defp resolve_gateway(opts, runner, log) do
    case {Keyword.fetch!(opts, :listener), runner} do
      {:forward, {:docker, image}} -> do_resolve_gateway(image, opts, log)
      _ -> {:ok, nil}
    end
  end

  defp do_resolve_gateway(image, opts, log) do
    args =
      ["run", "--rm"] ++
        host_gateway_args() ++ ["--entrypoint", "getent", image, "hosts", @docker_hostname]

    case System.cmd("docker", args, stderr_to_stdout: true) do
      {output, 0} ->
        # The h2spec image is amd64 and runs under emulation here, so
        # docker prints a platform WARNING onto the same stream: take the
        # first token that is actually an address, not the first token.
        case first_address(output) do
          {:ok, ip} ->
            log.("#{tag(opts)} the host is #{ip} from inside a container")
            {:ok, ip}

          :none ->
            {:error,
             "could not resolve #{@docker_hostname} from inside a container " <>
               "(#{brief(output)})"}
        end

      {output, status} ->
        {:error,
         "could not resolve #{@docker_hostname} from inside a container (#{status}: " <>
           "#{brief(output)}) — docker cannot reach the host, so h2spec would have nothing " <>
           "to connect to"}
    end
  end

  @doc false
  def first_address(output) do
    output
    |> String.split(~r/\s+/, trim: true)
    |> Enum.find_value(:none, fn token ->
      case :inet.parse_address(String.to_charlist(token)) do
        {:ok, _} -> {:ok, token}
        {:error, _} -> nil
      end
    end)
  end

  defp host_gateway_args do
    case :os.type() do
      {:unix, :linux} -> ["--add-host=#{@docker_hostname}:host-gateway"]
      _ -> []
    end
  end

  # Where the relay listens for the h2spec container. Docker Desktop
  # (macOS) delivers host traffic to the host's loopback, so loopback is
  # enough there and keeps the System Test identity off the LAN. On Linux
  # the container arrives on the docker bridge, so the relay binds the
  # BRIDGE GATEWAY rather than `0.0.0.0`: the origin holds the SAME port on
  # another address and a wildcard bind would collide with it.
  @doc false
  def relay_bind(opts, gateway) do
    case Keyword.get(opts, :relay_bind) do
      bind when is_binary(bind) and bind != "" ->
        bind

      _ ->
        # `gateway` is nil wherever the bridge has not been inspected — the
        # preflight hint builds its message before that. Naming loopback is
        # then a guess, but a hostless ":18081" is not an address at all.
        if match?({:unix, :linux}, :os.type()) and is_binary(gateway) and gateway != "" do
          gateway
        else
          "127.0.0.1"
        end
    end
  end

  # ── target reachability ──────────────────────────────────────────────

  # Forward runs get the H2cPreflight exchange instead: a relay that is not
  # started yet cannot be probed here, and "the proxy port is open" says
  # nothing about the chain behind it.
  defp check_target(opts) do
    case Keyword.fetch!(opts, :listener) do
      :forward -> :ok
      :reverse -> check_listener(opts)
    end
  end

  defp check_listener(opts) do
    port = Keyword.fetch!(opts, :reverse_tls_port)

    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :ok

      {:error, reason} ->
        {:error,
         "reverse TLS listener not reachable on 127.0.0.1:#{port} (#{inspect(reason)}) — " <>
           "start the target with ALTERNERA_REVERSE_PROXY_ENABLED=true or set CONFORMANCE_REVERSE_TLS_PORT"}
    end
  end

  # ── fixtures ─────────────────────────────────────────────────────────

  defp with_fixtures(opts, runner, gateway, paths, log) do
    api =
      Fixtures.new(
        api_base_url: Keyword.fetch!(opts, :api_base_url),
        api_key: Keyword.fetch!(opts, :api_key),
        tenant_id: Keyword.fetch!(opts, :tenant_id),
        tag: suite(opts)
      )

    with_fixtures(Keyword.fetch!(opts, :listener), api, opts, runner, gateway, paths, log)
  end

  # Each fixture's teardown sits in the `after` of the scope that created
  # it, so a crash anywhere still unwinds site → certificate → upstream →
  # tenant flag (the certificate can't be deleted while the site holds it).
  defp with_fixtures(:reverse, api, opts, runner, gateway, paths, log) do
    Fixtures.with_reverse_proxy_enabled(api, log, fn ->
      with {:ok, upstream_pid, upstream_port} <- start_upstream(opts, log) do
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
              execute(opts, runner, gateway, paths, log)
            end)
          end)
        after
          OkUpstream.stop(upstream_pid)
        end
      end
    end)
  end

  # Forward: no site, no certificate, no reverse-proxy flag. The identity,
  # the name resolution and the SSRF allowlist entry are PREREQUISITES the
  # preflight verifies with a real exchange; the only tenant writes are the
  # two protocol levers.
  #
  # `h2c` inbound admits the connection. Pinning outbound to H1 is what
  # makes the H2→H1 bridge engage: for an `http://` upstream the holder
  # otherwise dials h2c PRIOR KNOWLEDGE, which an HTTP/1.1-only origin
  # answers as a request and the connection 502s (the reverse door has an
  # explicit carve-out for the same shape; the forward door has none — see
  # `Fixtures.with_outbound_protocols_pinned/4` and
  # `docs/CONFORMANCE_FINDINGS.md`). Both doors then measure H2 ingress
  # plus the same bridge, which is what makes their diff the DOOR.
  defp with_fixtures(:forward, api, opts, runner, gateway, paths, log) do
    Fixtures.with_protocols(api, log, [:h2c], [:http1], fn ->
      Fixtures.with_outbound_protocols_pinned(api, log, [:http1], fn ->
        forward_fixtures(opts, runner, gateway, paths, log)
      end)
    end)
  end

  defp forward_fixtures(opts, runner, gateway, paths, log) do
    with {:ok, origin_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :origin_ip)) do
      with_origin(opts, origin_ip, Keyword.fetch!(opts, :h2spec_port), log, fn origin ->
        with_relay(opts, gateway, log, fn ->
          with :ok <- preflight(opts, origin, gateway, log) do
            execute(opts, runner, gateway, paths, log)
          end
        end)
      end)
    end
  end

  defp start_upstream(opts, log) do
    case OkUpstream.start_link() do
      {:ok, pid, port} ->
        log.("#{tag(opts)} OK upstream listening on 127.0.0.1:#{port}")
        {:ok, pid, port}

      {:error, reason} ->
        {:error, "could not start the OK upstream: #{inspect(reason)}"}
    end
  end

  defp with_origin(opts, ip, port, log, fun) do
    case ProbeUpstream.start(ip: ip, port: port) do
      {:ok, origin} ->
        log.("#{tag(opts)} origin on #{:inet.ntoa(ip)}:#{ProbeUpstream.port(origin)}")

        try do
          check_origin_survived(fun.(origin), origin, opts, log)
        after
          log.("#{tag(opts)} origin answered #{ProbeUpstream.request_count(origin)} request(s)")
          ProbeUpstream.stop(origin)
        end

      {:error, {:listen_failed, ip, port, reason}} ->
        {:error, origin_bind_message(ip, port, reason)}

      {:error, reason} ->
        {:error, "could not start the origin: #{inspect(reason)}"}
    end
  end

  # An origin that died half-way through turns every remaining case into a
  # proxy-produced error rather than a verdict about HTTP/2. That is worse
  # than no run, so it is a run-validity error rather than a matrix.
  defp check_origin_survived({:ok, _, _, _} = result, origin, opts, log) do
    if ProbeUpstream.alive?(origin) do
      result
    else
      log.("#{tag(opts)} the origin is gone")

      {:error,
       "the origin died during the run, so every case after it saw a proxy-generated error " <>
         "rather than an answer — the matrix would say nothing about HTTP/2. Re-run it."}
    end
  end

  defp check_origin_survived(other, _origin, _opts, _log), do: other

  defp origin_bind_message(ip, port, reason) do
    address = :inet.ntoa(ip)

    "could not bind the origin to #{address}:#{port} (#{inspect(reason)})" <>
      if reason == :eaddrnotavail do
        " — the alias is not up. On macOS: sudo ifconfig lo0 alias #{address} up"
      else
        " — set H2SPEC_PORT to a free port"
      end
  end

  defp with_relay(opts, gateway, log, fun) do
    bind = relay_bind(opts, gateway)
    port = Keyword.fetch!(opts, :h2spec_port)

    with {:ok, bind_ip} <- LoopbackRelay.parse_ip(bind),
         {:ok, source_ip} <- LoopbackRelay.parse_ip(Keyword.fetch!(opts, :source_ip)),
         {:ok, relay} <- start_relay(opts, bind_ip, bind, port, source_ip) do
      log.(
        "#{tag(opts)} relay #{bind}:#{port} → #{Keyword.fetch!(opts, :proxy_host)}:" <>
          "#{Keyword.fetch!(opts, :proxy_port)} from #{Keyword.fetch!(opts, :source_ip)}"
      )

      try do
        fun.()
      after
        LoopbackRelay.stop(relay)
        log.("#{tag(opts)} relay stopped")
      end
    end
  end

  defp start_relay(opts, bind_ip, bind, port, source_ip) do
    case LoopbackRelay.start(
           listen_ip: bind_ip,
           listen_port: port,
           connect_host: String.to_charlist(Keyword.fetch!(opts, :proxy_host)),
           connect_port: Keyword.fetch!(opts, :proxy_port),
           source_ip: source_ip
         ) do
      {:ok, relay} ->
        {:ok, relay}

      {:error, {:listen_failed, _ip, _port, reason}} ->
        {:error,
         "could not listen for h2spec on #{bind}:#{port} (#{inspect(reason)}) — set " <>
           "H2SPEC_PORT to a port free on BOTH #{bind} and " <> Keyword.fetch!(opts, :origin_ip)}

      {:error, reason} ->
        {:error, "could not start the relay: #{inspect(reason)}"}
    end
  end

  # ── preflight ────────────────────────────────────────────────────────

  # One h2c exchange through the whole chain before the 147. Every failure
  # below is a prerequisite an operator has to fix, and doing it once costs
  # one refusal rather than 147.
  defp preflight(opts, origin, gateway, log) do
    before = ProbeUpstream.request_count(origin)
    # Pinned so the hints below can name the address that was dialled
    # without re-deriving it from a gateway they do not carry.
    opts = Keyword.put(opts, :relay_bind, relay_bind(opts, gateway))

    outcome =
      H2cPreflight.run(
        host: Keyword.fetch!(opts, :relay_bind),
        port: Keyword.fetch!(opts, :h2spec_port),
        authority: "#{target_name(opts)}:#{Keyword.fetch!(opts, :h2spec_port)}",
        timeout_ms: 2_000
      )

    classify_preflight(opts, outcome, ProbeUpstream.request_count(origin) - before, log)
  end

  @doc false
  # The exchange's outcome, turned into the operator's next action. The
  # distinction that matters is "nothing spoke HTTP/2" (a link in the chain
  # is missing) vs "something answered, and it said no".
  def classify_preflight(opts, outcome, origin_answered, log \\ fn _ -> :ok end) do
    case preflight_hint(opts, outcome, origin_answered) do
      :ok ->
        log.("#{tag(opts)} preflight ok: h2c reached our origin through the proxy")
        :ok

      hint ->
        {:error, "#{tag(opts)} preflight failed — " <> hint}
    end
  end

  defp preflight_hint(_opts, {:ok, %{status: 200}}, answered) when answered > 0, do: :ok

  defp preflight_hint(opts, {:ok, %{status: 200}}, _answered) do
    "something other than our origin answered 200 — a mock, test or rule in the tenant " <>
      "intercepts `#{target_name(opts)}`; disable it for the run"
  end

  defp preflight_hint(opts, {:ok, %{status: 407}}, _answered) do
    "407: #{Keyword.fetch!(opts, :source_ip)} is not bound to a proxy user (run " <>
      "`mix run system_test/setup_tenants.exs`, and on macOS " <>
      "`sudo ifconfig lo0 alias #{Keyword.fetch!(opts, :source_ip)} up`)"
  end

  defp preflight_hint(_opts, {:ok, %{status: 429}}, _answered) do
    "429: the source address is rate-limited after earlier auth failures — wait 60s"
  end

  defp preflight_hint(opts, {:ok, %{status: status}}, _answered) do
    "#{status}: the proxy could not reach `#{target_name(opts)}:" <>
      "#{Keyword.fetch!(opts, :h2spec_port)}`. " <> route_cause(opts)
  end

  defp preflight_hint(opts, {:error, {:connect, reason}}, _answered) do
    "nothing accepted a connection on #{relay_bind(opts, nil)}:" <>
      "#{Keyword.fetch!(opts, :h2spec_port)} (#{inspect(reason)}) — that is the relay this " <>
      "run just started, so either the port is held by something else or the relay died"
  end

  # The forward port refuses a source it cannot authenticate by closing
  # without a byte — no GOAWAY, no 407, because there is no H2 connection
  # to say it on yet.
  defp preflight_hint(opts, {:error, :closed_before_ack}, _answered) do
    "the proxy closed the connection without sending anything, which is how the forward " <>
      "port refuses an unauthenticated source. Bind #{Keyword.fetch!(opts, :source_ip)} to a " <>
      "proxy user in the tenant (`mix run system_test/setup_tenants.exs`), and on macOS " <>
      "bring the alias up (`sudo ifconfig lo0 alias #{Keyword.fetch!(opts, :source_ip)} up`)"
  end

  # 0xb is HTTP_1_1_REQUIRED, which is what every gate refusal looks like:
  # h2spec would then score 147 identical reds that say nothing about H2.
  defp preflight_hint(_opts, {:error, {:goaway_before_ack, 0xB}}, _answered) do
    "the proxy answered GOAWAY(HTTP_1_1_REQUIRED) before the handshake finished — the " <>
      "tenant does not allow `h2c` inbound. The fixture widens the protocol list, so this " <>
      "means the widening did not take: check allowed_inbound_protocols on the tenant"
  end

  defp preflight_hint(_opts, {:error, {:goaway_before_ack, code}}, _answered) do
    "the proxy answered GOAWAY(0x#{Integer.to_string(code, 16)}) before the handshake " <>
      "finished, so it refused the connection rather than the request"
  end

  # F13's shape. It is fixed, and this is the gate that catches it coming
  # back: h2spec sends no HEADERS until the ACK arrives, so every one of
  # the 147 cases would time out.
  defp preflight_hint(_opts, {:error, :no_settings_ack}, _answered) do
    "the proxy never ACKed our SETTINGS (finding F13). h2spec's handshake waits for that " <>
      "ACK before it sends a single HEADERS frame, so the whole run would be timeouts. " <>
      "See docs/H2SPEC_FORWARD_PLAN.md §3"
  end

  defp preflight_hint(_opts, {:error, {:goaway, code}}, _answered) do
    "the proxy answered GOAWAY(0x#{Integer.to_string(code, 16)}) to a plain `GET /`"
  end

  defp preflight_hint(_opts, {:error, {:rst_stream, code}}, _answered) do
    "the proxy reset the stream (0x#{Integer.to_string(code, 16)}) on a plain `GET /`"
  end

  defp preflight_hint(_opts, {:error, {:closed_before_response, reason}}, _answered) do
    "the handshake completed but the request got no answer (#{inspect(reason)}) — the " <>
      "connection is reaching the proxy, so the break is between it and the origin"
  end

  defp preflight_hint(_opts, {:error, reason}, _answered) do
    "the exchange did not complete: #{inspect(reason)}"
  end

  # Two prerequisites produce the same failure to route, and naming both
  # when only one is missing sends an operator to edit a file that is
  # already right. The name is resolved here to say which half it is.
  defp route_cause(opts) do
    name = target_name(opts)
    origin_ip = Keyword.fetch!(opts, :origin_ip)
    expected = LoopbackRelay.parse_ip(origin_ip)

    case {:inet.getaddr(String.to_charlist(name), :inet), expected} do
      {{:ok, ip}, {:ok, ip}} ->
        "It RESOLVES correctly here (#{origin_ip}), so /etc/hosts is fine and the block is " <>
          "the SSRF allowlist: add `#{name}` to ssrf_connect_allowlist, or start the target " <>
          "with SSRF_CONNECT_ALLOWLIST=localhost,127.0.0.1,#{name} — either needs a restart." <>
          SsrfAllowlist.admin_hint(name)

      {{:ok, other}, _} ->
        "It resolves to #{:inet.ntoa(other)} here, not to the origin at #{origin_ip} — a " <>
          "`#{origin_ip} #{name}` line in /etc/hosts must win. If it points at the RELAY the " <>
          "proxy would dial itself, which is the loop this topology exists to avoid."

      {{:error, _}, _} ->
        "It does not resolve here: add `#{origin_ip} #{name}` to /etc/hosts, and put " <>
          "`#{name}` on the SSRF allowlist (ssrf_connect_allowlist / SSRF_CONNECT_ALLOWLIST " <>
          "— a config edit needs a restart)." <> SsrfAllowlist.admin_hint(name)
    end
  end

  # ── execution ────────────────────────────────────────────────────────

  defp execute(opts, runner, gateway, paths, log) do
    hostname = target_hostname(opts, runner)
    port = target_port(opts)
    log.("#{tag(opts)} runner=#{runner_description(runner)} target=#{hostname}:#{port}")

    {output, exit_status} = run_h2spec(runner, opts, gateway, hostname, paths.junit)

    cases = if File.exists?(paths.junit), do: H2specJunit.parse(File.read!(paths.junit)), else: []

    if cases == [] do
      File.write!(paths.log, output)

      {:error,
       "h2spec produced no usable JUnit report (exit #{exit_status}) — could it reach " <>
         "#{hostname}:#{port}? See #{paths.log}"}
    else
      s = H2specJunit.summary(cases)

      log.(
        "#{tag(opts)} #{s.total} cases: #{s.passed} passed, #{s.failed} failed, " <>
          "#{s.skipped} skipped"
      )

      {:ok, cases, runner_description(runner), output}
    end
  end

  @doc false
  def h2spec_args(opts, hostname, junit_path_for_runner) do
    tls =
      case Keyword.fetch!(opts, :listener) do
        # The reverse door is TLS+ALPN only; the forward door is h2c prior
        # knowledge, which is what the garden and probe forward suites
        # measure and what needs no certificate.
        :reverse -> ["-tk"]
        :forward -> []
      end

    ["-h", hostname, "-p", Integer.to_string(target_port(opts))] ++
      tls ++
      [
        "--strict",
        "-o",
        Integer.to_string(Keyword.get(opts, :case_timeout_s, @default_case_timeout_s)),
        "-j",
        junit_path_for_runner
      ] ++ Keyword.get(opts, :sections, [])
  end

  defp run_h2spec({:binary, path}, opts, _gateway, hostname, junit_path) do
    System.cmd(path, h2spec_args(opts, hostname, junit_path), stderr_to_stdout: true)
  end

  defp run_h2spec({:docker, image}, opts, gateway, hostname, junit_path) do
    mount_dir = Path.dirname(junit_path)
    in_container = "/reports/#{Path.basename(junit_path)}"

    System.cmd(
      "docker",
      docker_args(opts, image, gateway, mount_dir) ++
        h2spec_args(opts, hostname, in_container),
      stderr_to_stdout: true
    )
  end

  @doc false
  # Everything before the image's own arguments. The forward door needs
  # `--add-host <name>:<gateway>`: that name is what h2spec dials AND what
  # it puts in `:authority`, and inside the container it has to point at
  # the relay on the host.
  def docker_args(opts, image, gateway, mount_dir) do
    add_host =
      case Keyword.fetch!(opts, :listener) do
        :forward -> ["--add-host", "#{target_name(opts)}:#{gateway}"]
        :reverse -> host_gateway_args()
      end

    ["run", "--rm", "-v", "#{AlterneraProxy.Conformance.docker_mount_path(mount_dir)}:/reports"] ++
      add_host ++ [image]
  end

  # ── validity and annotation ──────────────────────────────────────────

  defp check_validity(opts, cases, log) do
    case H2specReport.validity_problems(cases) do
      [] ->
        :ok

      problems ->
        Enum.each(problems, &log.("#{tag(opts)} #{&1}"))

        {:error,
         "the run cannot be believed: #{Enum.join(problems, "; ")}. Reported as an error " <>
           "rather than diffed as a regression."}
    end
  end

  # The forward suite reads the newest reverse report and tags every case
  # that behaved differently at the two doors — the single most useful
  # output of having two suites, and the reason they share a corpus.
  # ── Waived cases ────────────────────────────────────────────────────────
  #
  # The register itself is `AlterneraProxy.Conformance.Waivers` — what qualifies
  # as a waiver, the long-form reasons, and the deliberate reds that are
  # pointedly NOT waived. Applied here, before annotation, so a waived case is
  # never counted as a difference from the reverse listener either.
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

  defp annotate(opts, cases, reports_dir, log) do
    case Keyword.fetch!(opts, :listener) do
      :reverse ->
        {cases, %{}}

      :forward ->
        case reverse_baseline(reports_dir) do
          {:ok, path, reverse} ->
            {annotated, info} = H2specReport.annotate_with_reverse(cases, reverse, path)

            log.(
              "#{tag(opts)} compared against #{path}: #{length(info["differing"])} of " <>
                "#{info["compared"]} case(s) differ from the reverse listener"
            )

            {annotated, Map.merge(forward_observations(), %{"reverse_baseline" => info})}

          :none ->
            log.(
              "#{tag(opts)} no completed #{suite_id(:reverse)} report under #{reports_dir} — " <>
                "cases are not annotated against the reverse listener"
            )

            {cases,
             Map.merge(forward_observations(), %{"reverse_baseline" => %{"missing" => true}})}
        end
    end
  end

  # Recorded because it is a deliberate deviation from the tenant's normal
  # configuration, and a reader comparing the two baselines is entitled to
  # know that the forward run's upstream leg was pinned to H1 rather than
  # simply happening to be H1.
  defp forward_observations do
    %{
      "upstream_leg" => %{
        "pinned" => "allowed_outbound_protocols narrowed to [http1] for the run",
        "why" =>
          "an http:// upstream otherwise takes the H2 holder's h2c prior-knowledge dial, " <>
            "which an HTTP/1.1-only origin cannot answer; pinning engages the H2→H1 bridge, " <>
            "the same stack the reverse suite measures"
      }
    }
  end

  @doc """
  The best reverse baseline under `reports_dir`, as `{:ok, path, report}`,
  or `:none`.

  Candidates are completed reports with at least one case, ranked by
  `{ran the whole suite, cases executed, newest}`. A section run compares
  only the cases it executed, so a full run from earlier in the day beats a
  three-case run from a minute ago — and the case count is what decides it
  for reports written before `selection` was recorded, which claim nothing
  about what they ran. Measured 2026-08-23: without the count, the newest
  such report was a TEN-case section run and the forward suite compared
  against ten cases while a 147-case baseline sat next to it.
  """
  @spec reverse_baseline(Path.t()) :: {:ok, Path.t(), map()} | :none
  def reverse_baseline(reports_dir) do
    regex = Conformance.report_file_regex(suite_id(:reverse))

    # The suite was renamed from the bare `h2spec` on 2026-08-23. The rename
    # moved the DB rows but NOT the reports already on disk, so on any
    # deployment whose reports predate it the current-name filter matched
    # nothing and the forward suite's per-case annotations went blank with no
    # error to explain it. Legacy-named reports are the same format — read them
    # as baselines too.
    legacy_regex = Conformance.report_file_regex(@legacy_reverse_suite_id)

    case File.ls(reports_dir) do
      {:ok, files} ->
        completed =
          files
          |> Enum.filter(&(Regex.match?(regex, &1) or Regex.match?(legacy_regex, &1)))
          |> Enum.flat_map(fn name ->
            path = Path.join(reports_dir, name)

            with {:ok, contents} <- File.read(path),
                 {:ok, %{"status" => "completed", "cases" => [_ | _]} = report} <-
                   Jason.decode(contents) do
              [{path, report}]
            else
              _ -> []
            end
          end)

        case pick_baseline(completed) do
          nil -> :none
          {path, report} -> {:ok, path, report}
        end

      {:error, _reason} ->
        :none
    end
  end

  # A DECLARED-full report is picked on recency alone — the same rule
  # `HttpGardenRunner.reverse_baseline/1` uses, and the one F33 is about. Case
  # count must NOT outrank the stamp here: a full run that legitimately reports
  # one case fewer than an older full run (h2spec's own case list moves between
  # versions) would otherwise keep the stale report as the baseline and
  # re-introduce exactly the phantom-diff storm F33 records.
  #
  # Only when nothing declares itself full does the count get a say: a report
  # written before `selection` existed claims nothing about what it ran, so its
  # case count is the sole evidence of fullness (see `declared_full_run?/1`).
  defp pick_baseline(completed) do
    case Enum.filter(completed, fn {_path, report} -> declared_full_run?(report) end) do
      [] -> Enum.max_by(completed, &undeclared_rank/1, fn -> nil end)
      declared -> Enum.max_by(declared, &stamp_of/1)
    end
  end

  defp undeclared_rank({path, report}) do
    {length(Map.get(report, "cases", [])), report_stamp(Path.basename(path))}
  end

  defp stamp_of({path, _report}), do: report_stamp(Path.basename(path))

  # "Newest" is the STAMP the filename carries, not the filename. Ranking on
  # the basename looks equivalent and is not: the legacy id `h2spec` and the
  # current `h2spec-reverse` share the prefix `conformance_h2spec` and then
  # differ on `_` (0x5F) against `-` (0x2D), so EVERY legacy-named report
  # sorts above EVERY current-named one, whatever its date. Measured
  # 2026-08-25, when the forward suite diffed a 144/0/3 run against the
  # pre-fix 101/45/1 baseline from the previous morning and reported 46
  # phantom differing cases — CONFORMANCE_FINDINGS.md F33.
  defp report_stamp(basename) do
    case Regex.run(~r/_(\d{8}_\d{6})\.json$/, basename) do
      [_, stamp] -> stamp
      _ -> ""
    end
  end

  # A report written before `selection` existed claims nothing about what
  # it ran, so it is not DECLARED full — its case count has to speak for it.
  defp declared_full_run?(report) do
    Map.get(report, "selection") == %{"cases" => [], "exclude" => []}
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

  defp brief(output) when is_binary(output), do: String.slice(output, 0, 400)
  defp brief(output), do: output |> inspect() |> String.slice(0, 400)

  defp to_message(reason) when is_binary(reason), do: reason
  defp to_message(reason), do: inspect(reason)
end
