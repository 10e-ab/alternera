# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/alpn_simulator.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.BridgeH2ToH1Test do
  @moduledoc """
  System tests for the H2-inbound → H1-upstream bridge engaged via the
  `H2HolderCodec` ALPN-mismatch fallback. Runs against the live proxy
  on PROXY_PORT (default 8900) with HTTPS Bandit upstreams that
  advertise only `http/1.1` in ALPN.

  Covers three behaviours that bit production after feature 024:

    1. **Cookie coalescing** — RFC 7540 §8.1.2.5: H2 clients may split
       Cookie into multiple HPACK entries; on H1 conversion the bridge
       MUST concatenate with `; ` so strict ingress servers (e.g.
       sticky-session ingress controllers) see a single Cookie header.

    2. **DATA frame size split** — RFC 7540 §6.5.2 default
       `SETTINGS_MAX_FRAME_SIZE` is 16384. H1 body chunks may be larger
       (up to 64 KiB from the socket recv). The bridge MUST split DATA
       frames at the peer's max-frame-size; otherwise Chrome treats it
       as a connection-level `FRAME_SIZE_ERROR` and tears the H2
       connection down (observed: cascade of `inbound send failed:
       :closed` for every parallel in-flight bridge stream).

    3. **Chunked-encoding unwrap** — H2 has no `Transfer-Encoding`. The
       bridge must decode chunked H1 responses into raw body bytes
       before relaying as H2 DATA. Forwarding the `<size>\\r\\n…0\\r\\n
       \\r\\n` framing verbatim breaks gzip decoding on the client (the
       SPA-stalls-after-main-page production symptom).

  Requires: proxy running on PROXY_PORT; tenant configured with
  `ssl_skip_verification_hostnames: ["localhost"]` so the H1 outbound
  TLS connect accepts the self-signed test cert.
  """

  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :bridge_h2_to_h1

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{AlpnSimulator, SystemTestHelper}

  setup_all do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on PROXY_PORT (default 8900) for system tests"
    end

    Authenticator.init_cache()

    case AlpnSimulator.ensure_test_certificate() do
      {:ok, _cert, _key} ->
        Logger.info("Test certificates ready")

      {:error, reason} ->
        Logger.warning("Test cert generation failed: #{inspect(reason)} — some assertions may fail")
    end

    :ok
  end

  setup do
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  # An HTTPS Bandit listener that:
  #   * advertises only `http/1.1` in ALPN (Bandit derives this from
  #     `protocols: [:http1]`) — so the H2 outbound from the proxy fails
  #     ALPN negotiation and the bridge fallback engages
  #   * routes paths to behaviours we want to assert on (cookie echo,
  #     large body, chunked response)
  defp start_h1_upstream(port \\ 9450) do
    cert_path = Path.join([File.cwd!(), "priv", "cert", "selfsigned.pem"])
    key_path = Path.join([File.cwd!(), "priv", "cert", "selfsigned_key.pem"])

    {:ok, pid} =
      Bandit.start_link(
        plug: __MODULE__.UpstreamPlug,
        scheme: :https,
        port: port,
        ip: {127, 0, 0, 1},
        thousand_island_options: [
          transport_options: [
            certfile: cert_path,
            keyfile: key_path
          ],
          num_acceptors: 1
        ],
        http_1_options: [enabled: true],
        http_2_options: [enabled: false]
      )

    {pid, port}
  end

  defmodule UpstreamPlug do
    @behaviour Plug
    import Plug.Conn

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%Plug.Conn{request_path: "/cookie-echo"} = conn, _opts) do
      cookies = get_req_header(conn, "cookie")

      conn
      |> put_resp_header("x-cookie-count", to_string(length(cookies)))
      |> put_resp_header("x-cookie-value", List.first(cookies) || "")
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "cookies-recorded")
    end

    def call(%Plug.Conn{request_path: "/large-body"} = conn, _opts) do
      # 100 KiB body — well above default H2 SETTINGS_MAX_FRAME_SIZE
      # (16384). If the bridge fails to split, Chrome/Mint will abort
      # with a frame-size error and the proxy request raises.
      body = :binary.copy(<<"x">>, 100 * 1024)

      conn
      |> put_resp_content_type("application/octet-stream")
      |> send_resp(200, body)
    end

    def call(%Plug.Conn{request_path: "/chunked"} = conn, _opts) do
      # `send_chunked` forces Bandit to emit `Transfer-Encoding: chunked`
      # over HTTP/1.1 — the bridge must decode the chunks and forward
      # raw bytes as H2 DATA.
      conn = send_chunked(conn, 200)
      {:ok, conn} = chunk(conn, "alpha-")
      {:ok, conn} = chunk(conn, "beta-")
      {:ok, conn} = chunk(conn, "gamma")
      conn
    end

    def call(conn, _opts) do
      send_resp(conn, 404, "not found")
    end
  end

  describe "Cookie coalescing (RFC 7540 §8.1.2.5)" do
    test "multiple H2 cookie headers reach H1 upstream as a single `; `-joined Cookie" do
      {sup, port} = start_h1_upstream(9451)
      on_exit(fn ->
        if Process.alive?(sup) do
          try do
            Supervisor.stop(sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      cookies = [
        {"cookie", "app-sticky=abc|def"},
        {"cookie", "XSRF-TOKEN=token-uuid"},
        {"cookie", "session=opaque-jwt-value"}
      ]

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(
          to: "https://localhost:#{port}/cookie-echo",
          headers: cookies
        )

      assert response.status == 200, "bridge must succeed; got status #{response.status}"

      header_value = fn name ->
        response.headers
        |> Enum.find_value(fn {k, v} ->
          if String.downcase(k) == name, do: v
        end)
      end

      assert header_value.("x-cookie-count") == "1",
             "Upstream must see exactly one Cookie header; saw #{header_value.("x-cookie-count")}"

      assert header_value.("x-cookie-value") ==
               "app-sticky=abc|def; XSRF-TOKEN=token-uuid; session=opaque-jwt-value",
             "Coalesced Cookie value must use `; ` separator in original order; got " <>
               inspect(header_value.("x-cookie-value"))
    end
  end

  describe "DATA frame size split (RFC 7540 §6.5.2 default SETTINGS_MAX_FRAME_SIZE)" do
    test "100 KiB body delivers end-to-end without an H2 frame-size abort" do
      {sup, port} = start_h1_upstream(9452)
      on_exit(fn ->
        if Process.alive?(sup) do
          try do
            Supervisor.stop(sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:#{port}/large-body")

      assert response.status == 200,
             "bridge must deliver large body; got status #{response.status}"

      expected = :binary.copy(<<"x">>, 100 * 1024)

      assert byte_size(response.body) == byte_size(expected),
             "Bridge truncated the response: expected #{byte_size(expected)} bytes, " <>
               "got #{byte_size(response.body)}. " <>
               "If the bridge sent a >16384 byte DATA frame, Mint would have aborted " <>
               "the H2 connection here."

      assert response.body == expected, "Body content mismatch"
    end
  end

  describe "Chunked transfer-encoding unwrap" do
    test "chunked H1 response is decoded into raw body before H2 DATA" do
      {sup, port} = start_h1_upstream(9453)
      on_exit(fn ->
        if Process.alive?(sup) do
          try do
            Supervisor.stop(sup, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end
        end
      end)

      {response, _test_id} =
        SystemTestHelper.make_proxy_request(to: "https://localhost:#{port}/chunked")

      assert response.status == 200, "got status #{response.status}"

      # H2 forbids Transfer-Encoding (RFC 7540 §8.1.2.2). Even though
      # the H1 upstream used chunked, the proxy must strip the header.
      transfer_encoding =
        response.headers
        |> Enum.find_value(fn {k, v} ->
          if String.downcase(k) == "transfer-encoding", do: v
        end)

      refute transfer_encoding,
             "H2 response MUST NOT carry Transfer-Encoding; saw #{inspect(transfer_encoding)}"

      assert response.body == "alpha-beta-gamma",
             "Body must be the unwrapped chunks, not the chunked framing; got " <>
               inspect(response.body)
    end
  end
end

ExUnit.run()
