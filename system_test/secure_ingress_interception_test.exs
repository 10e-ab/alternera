# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Alternera.SystemTest.Bootstrap.start()

# TLS client/server fixtures (mtls_client/2, mtls_server/1, cert_cn/1). Not
# compiled in dev env, so loaded explicitly here (028/029 precedent).
Code.require_file("test/support/mtls_fixtures.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule Alternera.SystemTest.SecureIngressInterceptionTest do
  @moduledoc """
  End-to-end validation of feature 029 AMENDMENT 5 — inner-TLS interception on
  the TLS leg — against the LIVE proxy (quickstart §10; contract
  `specs/029-secure-forward-proxy/contracts/listener_behavior.md` §7).

  A CONNECT arriving *inside* the TLS leg is intercepted under exactly the
  conditions the plain leg already intercepts (tenant configured, host not
  ignored, tenant CA available), so https:// traffic through the secure ingress
  is recorded per request instead of only at connection level. The integration
  suite (`test/integration/secure_ingress_interception_test.exs`) proves the
  mechanism in-process; this file proves it survives the real listener, the
  real settings cache and the real recording pipeline.

  ADAPTIVE, like its sibling `secure_forward_proxy_test.exs`:

    * a TLS probe decides whether the live server terminates TLS on the proxy
      port at all — without `SECURE_INGRESS_CERTFILE/KEYFILE` (quickstart §0)
      every test here is excluded, since all of them need the TLS leg;
    * a CA probe decides whether the System Test tenant owns an ACTIVE CA.
      Interception mints a leaf from it, so with no CA the proxy passes the
      tunnel through by design (`:no_active_ca`) and the interception tests
      are excluded — §10c still runs and proves the passthrough half.

  ## Why the tunnel is opened WITHOUT a client certificate

  Interception is decided from the tenant and the host, never from how the
  connection authenticated. Source 127.0.0.3 is the System Test tenant's
  IP-authed user, so a plain (no-client-cert) TLS leg reaches the same
  `dial_and_relay/5` with the same tenant context — one less moving part than
  registering an access certificate per test. Cert-authenticated tunnels are
  covered by `secure_forward_proxy_test.exs` §§3–6.

  ## Two settings this file borrows and restores

    * `ssl_skip_verification_hostnames` — the in-test origin is self-signed,
      and the proxy's UPSTREAM leg still runs `verify_peer`. Without the skip,
      interception succeeds but the upstream dial fails, which looks exactly
      like an interception failure (recorded finding, T050).
    * `ignored_hosts` — the plain leg's own passthrough opt-out, reused
      verbatim by the TLS leg. §10c sets it to force the passthrough half.

  Both are read, overwritten and restored around the suite (the
  `tls_verification_502_test.exs` / `large_payload_test.exs` pattern).

  Run with:
      ./system_test/run_system_test.sh system_test/secure_ingress_interception_test.exs
  Requires: proxy on :8888, Phoenix on :4000 (dev defaults) — see
  quickstart §0 for the env vars.
  """

  use ExUnit.Case, async: false

  @moduletag :system_test

  alias Alternera.SystemTest.SystemTestHelper
  alias Alternera.Test.MtlsFixtures

  @phoenix_port System.get_env("PHOENIX_PORT", "4000")
  @mcp_url "http://localhost:#{@phoenix_port}/mcp"
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @bind_ip {127, 0, 0, 3}

  # The CONNECT host. Everything below — the skip-verification entry, the
  # ignored-hosts entry, the minted leaf's CN — is keyed on it.
  @origin_host "127.0.0.1"

  # Sent on the intercepted request so the recorded request headers can be
  # matched on something no other traffic on this dev box would carry.
  @probe_header "x-interception-probe"

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port #{@proxy_port} for system tests"
    end

    unless phoenix_running do
      raise "Phoenix must be running on port #{@phoenix_port} for the MCP steps"
    end

    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    original_skip_hosts = tenant.ssl_skip_verification_hostnames || []
    original_ignored_hosts = tenant.ignored_hosts || []

    on_exit(fn ->
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, original_skip_hosts)
      set_ignored_hosts!(api_key, original_ignored_hosts)
    end)

    # The upstream leg must tolerate the self-signed in-test origin, or every
    # intercepted request 502s and the failure reads as "interception broke".
    {:ok, _} =
      SystemTestHelper.update_tenant_ssl_skip_hosts(
        tenant,
        Enum.uniq([@origin_host | original_skip_hosts])
      )

    {:ok, tenant: tenant, api_key: api_key, original_ignored_hosts: original_ignored_hosts}
  end

  setup %{api_key: api_key, original_ignored_hosts: original_ignored_hosts} do
    # Each test states its own interception intent; start from "not ignored"
    # so a §10c failure cannot leak passthrough into the next test.
    set_ignored_hosts!(api_key, Enum.reject(original_ignored_hosts, &(&1 == @origin_host)))

    origin = MtlsFixtures.mtls_server(client_auth: :none)
    on_exit(fn -> origin.stop.() end)

    %{origin: origin, origin_cert_der: MtlsFixtures.fixtures().server.cert_der}
  end

  # ---------------------------------------------------------------------------
  # §10a the inner leg is terminated by the proxy, not by the origin
  # ---------------------------------------------------------------------------

  @tag :tls
  @tag :requires_ca
  test "§10a an intercepted CONNECT presents a proxy-minted leaf, not the origin's cert", ctx do
    {sock, inner} = tunnel_and_inner_connect!(ctx.origin.port)

    assert {:ok, peer_der} = :ssl.peercert(inner), "the inner leg must present a certificate"

    refute peer_der == ctx.origin_cert_der,
           "the inner leg presented the ORIGIN's real certificate — the tunnel was " <>
             "passed through blind instead of intercepted"

    # Positive half: a minted leaf carries the CONNECT host, so this cannot be
    # satisfied by some unrelated certificate merely differing from the origin's.
    # Both spellings accepted for the same reason as the integration suite —
    # loopback certificates are minted under either name.
    assert MtlsFixtures.cert_cn(peer_der) in [@origin_host, "localhost"],
           "the minted leaf must be issued for the CONNECT host, got CN: " <>
             inspect(MtlsFixtures.cert_cn(peer_der))

    close_inner(sock, inner)
  end

  # ---------------------------------------------------------------------------
  # §10b the decrypted request is relayed AND recorded per request
  # ---------------------------------------------------------------------------

  @tag :tls
  @tag :requires_ca
  test "§10b the decrypted inner request reaches the origin and is recorded", ctx do
    {sock, inner} = tunnel_and_inner_connect!(ctx.origin.port)

    path = unique_path("intercepted")
    probe = "probe-#{token()}"

    :ok = :ssl.send(inner, inner_get(path, ctx.origin.port, probe))

    response = read_inner_response(inner)

    # The origin's own answer, relayed back through the intercepted tunnel —
    # this is what separates "we terminated the TLS" from "we terminated the
    # TLS and then actually completed the upstream hop".
    assert response =~ "HTTP/1.1 200", "expected the origin's 200, got: #{inspect(response)}"
    assert response =~ "ok", "expected the origin's body, got: #{inspect(response)}"

    close_inner(sock, inner)

    assert eventually(fn -> find_log(ctx.api_key, path) != nil end),
           "the decrypted inner request must be recorded as an http_exchange — " <>
             "blind passthrough records nothing per request"

    log = find_log(ctx.api_key, path)

    # ── the request line, as the proxy saw it decrypted ────────────────────
    assert log["method"] == "GET", "recorded method: #{inspect(log["method"])}"

    assert String.starts_with?(log["url"], "https://"),
           "the intercepted exchange must be recorded with its client-facing https:// " <>
             "scheme, got: #{inspect(log["url"])}"

    assert log["client_protocol"] =~ "1.1",
           "recorded client protocol: #{inspect(log["client_protocol"])}"

    # ── headers, both directions ───────────────────────────────────────────
    assert header_value(log["headers"], @probe_header) == probe,
           "the decrypted REQUEST headers must be recorded, got: #{inspect(log["headers"])}"

    response_log = log["response"] || %{}

    assert response_log["status_code"] == 200,
           "recorded status: #{inspect(response_log["status_code"])}"

    assert header_value(response_log["response_headers"], "content-type") =~ "text/plain",
           "the origin's RESPONSE headers must be recorded, got: " <>
             inspect(response_log["response_headers"])

    # ── body ───────────────────────────────────────────────────────────────
    # Response side only: the fixture origin answers as soon as the headers
    # land and then closes, so a request body would race its close. Request
    # bodies over the intercepted path are covered by the body-handling suites.
    assert response_log["response_body"] =~ "ok",
           "the origin's response body must be recorded, got: " <>
             inspect(response_log["response_body"])

    # ── the tie to the TLS connection ──────────────────────────────────────
    # The fact unique to this feature: the exchange must hang off the TLS leg's
    # OWN inbound_connections row, not float free or attach to a plain one.
    # Not exposed over MCP, so read it directly (the tls_verification_502_test
    # precedent).
    assert [inbound_id, tls_to_proxy, auth_method] = exchange_connection_row(ctx.tenant.id, path),
           "no http_exchanges row found for #{path} when reading the connection tie"

    refute is_nil(inbound_id),
           "the intercepted exchange must be tied to the TLS connection's " <>
             "inbound_connections row"

    assert tls_to_proxy == true,
           "the exchange must be tied to a TLS-to-proxy connection, got " <>
             "tls_to_proxy=#{inspect(tls_to_proxy)} auth_method=#{inspect(auth_method)}"
  end

  # ---------------------------------------------------------------------------
  # §10c the opt-out still works — ignored host stays blind passthrough
  # ---------------------------------------------------------------------------

  @tag :tls
  test "§10c an ignored host stays passthrough — the client sees the real origin cert", ctx do
    # The plain leg's own opt-out, reused verbatim: there is no TLS-leg-specific
    # knob, and this test is the guard against interception becoming unconditional.
    set_ignored_hosts!(ctx.api_key, [@origin_host])

    {sock, inner} = tunnel_and_inner_connect!(ctx.origin.port)

    assert {:ok, peer_der} = :ssl.peercert(inner)

    assert peer_der == ctx.origin_cert_der,
           "an ignored host must NOT be intercepted — the client must see the " <>
             "origin's real certificate"

    path = unique_path("passthrough")

    :ok = :ssl.send(inner, inner_get(path, ctx.origin.port))

    _ = read_inner_response(inner)
    close_inner(sock, inner)

    # Grant recording the same window §10b's poll would have used, so this
    # cannot pass merely by racing ahead of the writer.
    Process.sleep(5_000)

    assert recorded_urls(ctx.api_key, path) == [],
           "a passed-through tunnel must produce no per-request exchange rows"
  end

  # ---------------------------------------------------------------------------
  # §10d a failed inner handshake closes the tunnel — never a silent strip
  # ---------------------------------------------------------------------------

  @tag :tls
  @tag :requires_ca
  test "§10d a failed inner handshake closes the tunnel instead of relaying onward", ctx do
    assert {:ok, sock} = tls_connect()
    assert connect!(sock, ctx.origin.port) =~ "HTTP/1.1 200"

    # Not a ClientHello: a valid TLS record header (handshake, TLS 1.2) wrapping
    # garbage, so the proxy commits to an inner handshake and then fails it —
    # rather than rejecting the bytes as non-TLS before one starts.
    :ok = :ssl.send(sock, <<0x16, 0x03, 0x03, 0x00, 0x10>> <> :crypto.strong_rand_bytes(16))

    assert tunnel_closed?(sock),
           "a failed inner MITM handshake must close the tunnel; relaying the bytes " <>
             "onward would silently downgrade an interception the tenant asked for"

    assert Enum.all?(ctx.origin.events.(), &match?({:handshake_error, _}, &1)),
           "the garbage must never reach the origin as a successful handshake, got " <>
             "origin events: #{inspect(ctx.origin.events.())}"

    :ssl.close(sock)
  end

  # ---------------------------------------------------------------------------
  # TLS leg + tunnel helpers
  # ---------------------------------------------------------------------------

  defp tls_connect do
    MtlsFixtures.mtls_client(@proxy_port,
      identity: :none,
      alpn: ["http/1.1"],
      ssl_opts: [ip: @bind_ip]
    )
  end

  # Establish a CONNECT tunnel through the TLS leg and complete an inner TLS
  # handshake inside it. Returns {outer_sslsocket, inner_sslsocket}.
  defp tunnel_and_inner_connect!(origin_port) do
    assert {:ok, sock} = tls_connect()

    response = connect!(sock, origin_port)
    assert response =~ "HTTP/1.1 200", "CONNECT must be granted, got: #{inspect(response)}"

    case inner_tls_connect(sock) do
      {:ok, inner} ->
        {sock, inner}

      {:error, reason} ->
        flunk("inner TLS handshake through the tunnel failed: #{inspect(reason)}")
    end
  end

  defp connect!(sock, origin_port) do
    request =
      "CONNECT #{@origin_host}:#{origin_port} HTTP/1.1\r\n" <>
        "Host: #{@origin_host}:#{origin_port}\r\n\r\n"

    :ok = :ssl.send(sock, request)

    case :ssl.recv(sock, 0, 15_000) do
      {:ok, bytes} -> bytes
      {:error, reason} -> flunk("CONNECT exchange failed: #{inspect(reason)}")
    end
  end

  # `:ssl.connect/4` cannot attach to an `:sslsocket` (OTP attaches only to a
  # gen_tcp port), so the inner handshake runs over a loopback socket pair whose
  # bytes a pump copies to/from the outer TLS socket — the technique proven in
  # `specs/029-secure-forward-proxy/tls_in_tls_spike.exs`. TEST-SIDE ONLY: the
  # proxy's own inner handshake rides the `cb_info` transport (SecureIngress.
  # TlsInTls), no loopback socket involved.
  defp inner_tls_connect(ssl_outer) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_addr, lport}} = :inet.sockname(listener)
    {:ok, pump_side} = :gen_tcp.connect({127, 0, 0, 1}, lport, [:binary, active: false])
    {:ok, inner_side} = :gen_tcp.accept(listener, 5_000)
    :gen_tcp.close(listener)

    pumper = spawn(fn -> pump_loop(ssl_outer, pump_side) end)

    :ok = :ssl.controlling_process(ssl_outer, pumper)
    :ok = :gen_tcp.controlling_process(pump_side, pumper)
    send(pumper, :go)

    on_exit(fn -> if Process.alive?(pumper), do: Process.exit(pumper, :kill) end)

    :ssl.connect(inner_side, [verify: :verify_none, mode: :binary, active: false], 15_000)
  end

  defp pump_loop(ssl_outer, tcp) do
    # Wait for ownership of BOTH sockets before arming active mode, or the first
    # inner record can be delivered to the previous owner and lost.
    receive do
      :go -> :ok
    after
      5_000 -> exit(:no_ownership_handoff)
    end

    :ok = :ssl.setopts(ssl_outer, active: true)
    :ok = :inet.setopts(tcp, active: true)
    do_pump(ssl_outer, tcp)
  end

  defp do_pump(ssl_outer, tcp) do
    receive do
      {:ssl, ^ssl_outer, data} ->
        :gen_tcp.send(tcp, data)
        do_pump(ssl_outer, tcp)

      {:tcp, ^tcp, data} ->
        :ssl.send(ssl_outer, data)
        do_pump(ssl_outer, tcp)

      {:ssl_closed, ^ssl_outer} ->
        :gen_tcp.close(tcp)

      {:tcp_closed, ^tcp} ->
        :ssl.close(ssl_outer)

      _other ->
        do_pump(ssl_outer, tcp)
    end
  end

  # Random, not `System.unique_integer/1`: that counter restarts with each run,
  # so a re-run inside the search window could reuse a path and assert against
  # the PREVIOUS run's recorded exchange.
  defp token, do: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

  defp unique_path(prefix), do: "/#{prefix}-#{token()}"

  # Origin-form GET for inside the tunnel. The port belongs in `Host` (RFC 7230
  # §5.4: it is omitted only for the scheme's default), and it matters here
  # beyond pedantry — on the intercepted leg the upstream target is derived from
  # `Host`, so a bare `Host: 127.0.0.1` sends the request to :443 rather than to
  # the origin we tunnelled to.
  defp inner_get(path, origin_port, probe \\ nil) do
    probe_header = if probe, do: "#{@probe_header}: #{probe}\r\n", else: ""

    "GET #{path} HTTP/1.1\r\nHost: #{@origin_host}:#{origin_port}\r\n" <>
      probe_header <> "Connection: close\r\n\r\n"
  end

  # The origin answers `Connection: close`, so "read until closed" is the whole
  # response — no content-length bookkeeping needed.
  defp read_inner_response(inner, acc \\ <<>>) do
    case :ssl.recv(inner, 0, 15_000) do
      {:ok, bytes} -> read_inner_response(inner, acc <> bytes)
      {:error, :closed} -> acc
      {:error, _reason} -> acc
    end
  end

  defp close_inner(sock, inner) do
    _ = :ssl.close(inner)
    _ = :ssl.close(sock)
    :ok
  end

  # The tunnel is "closed" if the outer socket reports closure, or the proxy
  # answers the failed handshake with an alert and then goes away.
  defp tunnel_closed?(sock) do
    case :ssl.recv(sock, 0, 15_000) do
      {:error, :closed} -> true
      {:error, :timeout} -> false
      {:ok, _alert_or_bytes} -> match?({:error, :closed}, :ssl.recv(sock, 0, 15_000))
      {:error, _other} -> true
    end
  end

  defp eventually(fun, remaining_ms \\ 20_000) do
    cond do
      fun.() ->
        true

      remaining_ms <= 0 ->
        false

      true ->
        Process.sleep(500)
        eventually(fun, remaining_ms - 500)
    end
  end

  # ---------------------------------------------------------------------------
  # MCP helpers (pattern: system_test/secure_forward_proxy_test.exs)
  # ---------------------------------------------------------------------------

  defp mcp_call(tool_name, arguments, api_key) do
    case Req.post(@mcp_url,
           json: %{
             jsonrpc: "2.0",
             id: System.unique_integer([:positive]),
             method: "tools/call",
             params: %{name: tool_name, arguments: %{input: arguments}}
           },
           headers: [
             {"authorization", "Bearer #{api_key}"},
             {"content-type", "application/json"}
           ]
         ) do
      {:ok, resp} -> resp
      {:error, reason} -> raise "MCP request failed: #{inspect(reason)}"
    end
  end

  defp assert_mcp_success(resp) do
    assert resp.status == 200, "Expected 200, got #{resp.status}: #{inspect(resp.body)}"
    result = resp.body["result"]
    assert is_map(result), "Expected result map, got: #{inspect(resp.body)}"
    [%{"text" => text} | _] = result["content"]
    refute result["isError"] == true, "Expected MCP success, got error: #{text}"
    Jason.decode!(text)
  end

  defp set_ignored_hosts!(api_key, hosts) do
    assert_mcp_success(mcp_call("update_tenant_recording", %{ignored_hosts: hosts}, api_key))
    # Let the settings cache pick the write up before the next dial decides.
    Process.sleep(300)
    :ok
  end

  defp recorded_urls(api_key, path_fragment) do
    for log <- search_logs(api_key, path_fragment), is_binary(log["url"]), do: log["url"]
  end

  defp find_log(api_key, path_fragment) do
    api_key |> search_logs(path_fragment) |> List.first()
  end

  defp search_logs(api_key, path_fragment) do
    data =
      assert_mcp_success(
        mcp_call(
          "search_http_proxy_logs",
          %{hours: 1, url_contains: path_fragment, detail: true},
          api_key
        )
      )

    data["logs"] || []
  end

  # Header keys are stored with their ORIGINAL casing, so every read of them
  # must be case-insensitive.
  defp header_value(headers, name) when is_map(headers) do
    wanted = String.downcase(name)

    Enum.find_value(headers, fn {key, value} ->
      if String.downcase(key) == wanted, do: to_string(value)
    end)
  end

  defp header_value(_headers, _name), do: nil

  # `inbound_connection_id` is not exposed over MCP, so the connection tie is
  # read straight from the shared database. TrafficRepo writes into the same
  # database the runner's Repo is connected to, so one query sees both tables.
  #
  # ⚠️ Compare `tenant_id` AS A UUID, never `tenant_id::text = $1`.
  # `http_exchanges` is LIST-partitioned on `tenant_id`, and casting the
  # partition key defeats pruning: the planner scans all 108 partitions instead
  # of the 6 belonging to this tenant. With a leading-wildcard `url LIKE` on top
  # (no index can serve it) that took **>32 s against 4.6M rows where the pruned
  # form takes 117 ms** — the test died on ExUnit's 60 s timeout inside this
  # function and read as an interception failure. The `tenant_id::text` form in
  # tls_verification_502_test.exs is harmless only because `certificate_errors`
  # is not partitioned; do not copy it onto a partitioned table.
  #
  # `requested_at` is bounded for the same reason, and to the same window
  # `find_log/2` already passes to search_http_proxy_logs (`hours: 1`).
  #
  # The comparison stays uncast on BOTH sides, so `tenant_id` is bound as a real
  # uuid — which is why the id is dumped to its 16-byte form first. Writing
  # `$1::uuid` instead makes Postgrex demand that binary anyway
  # (DBConnection.EncodeError on a 36-char string), and `::text` on the column is
  # the trap described above.
  defp exchange_connection_row(tenant_id, path_fragment) do
    result =
      Alternera.Repo.query!(
        """
        SELECT e.inbound_connection_id::text, c.tls_to_proxy, c.auth_method
        FROM http_exchanges e
        LEFT JOIN inbound_connections c ON c.id = e.inbound_connection_id
        WHERE e.tenant_id = $1
          AND e.url LIKE $2
          AND e.requested_at >= now() - interval '1 hour'
        ORDER BY e.requested_at DESC
        LIMIT 1
        """,
        [Ecto.UUID.dump!(tenant_id), "%" <> path_fragment <> "%"]
      )

    List.first(result.rows)
  end
end

# ---------------------------------------------------------------------------
# Probes: what can this live server actually exercise?
# ---------------------------------------------------------------------------

# 1. Does the server terminate TLS on the proxy port? Every test here needs the
#    TLS leg, so without it the whole file is excluded (the plain-leg CONNECT
#    interception it mirrors is covered by ssl_mitm_test.exs).
tls_on? =
  case :ssl.connect(
         ~c"127.0.0.1",
         String.to_integer(System.get_env("PROXY_PORT", "8888")),
         [verify: :verify_none, active: false, mode: :binary],
         4_000
       ) do
    {:ok, sock} ->
      :ssl.close(sock)
      true

    {:error, _} ->
      false
  end

# 2. Does the System Test tenant own an ACTIVE CA? Interception mints its leaf
#    from that CA; with none the proxy passes through by design
#    (`{:error, :no_active_ca}` → passthrough), so asserting interception would
#    be asserting a configuration the tenant does not have. Any probe failure
#    counts as "no CA" — the printout below says which way it went.
active_ca? =
  try do
    api_key = Alternera.SystemTest.SystemTestHelper.get_system_test_api_key()

    response =
      Req.post!("http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/mcp",
        json: %{
          jsonrpc: "2.0",
          id: 1,
          method: "tools/call",
          params: %{name: "list_tenant_certificates", arguments: %{input: %{}}}
        },
        headers: [
          {"authorization", "Bearer #{api_key}"},
          {"content-type", "application/json"}
        ]
      )

    [%{"text" => text} | _] = response.body["result"]["content"]
    Enum.any?(Jason.decode!(text)["certificates"] || [], & &1["active"])
  rescue
    _ -> false
  end

IO.puts("Secure ingress TLS on the live proxy: #{if tls_on?, do: "ENABLED", else: "DISABLED"}")
IO.puts("Active tenant CA for interception:    #{if active_ca?, do: "PRESENT", else: "ABSENT"}")

unless tls_on? do
  IO.puts("  → all tests excluded; start the server per quickstart §0 to run them")
end

unless active_ca? do
  IO.puts("  → §10a/§10b/§10d excluded; provision a tenant CA to run the interception half")
end

exclusions =
  [] ++
    if(tls_on?, do: [], else: [:tls]) ++
    if(active_ca?, do: [], else: [:requires_ca])

ExUnit.configure(exclude: exclusions)

# Run the tests and exit with proper code (MANDATORY trailing runner — a file
# without it is marked PASSED with 0 tests).
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
