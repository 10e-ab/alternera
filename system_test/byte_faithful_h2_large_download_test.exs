# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

# Load protocol helpers
Code.require_file("system_test/support/protocol_request_helper.ex")
Code.require_file("system_test/support/protocol_assertion.ex")

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2LargeDownloadTest do
  @moduledoc """
  Regression for HTTP/2 large-response stalling on the byte-faithful path,
  exercised across both inbound HTTP/2 flavours.

  Symptom (caught in production 2026-04-29 against
  `https://api-monitor.acme.com/assets/js/app.js`): large JS bundles
  delivered over byte-faithful H2 hung in the browser after the first
  ~64 KB. Root cause: the proxy received DATA from upstream, forwarded
  it to the inbound peer, but never emitted WINDOW_UPDATE back to
  upstream — so upstream's send window stayed depleted and the response
  stalled at one stream window's worth of data. Fix: per-hop eager
  WINDOW_UPDATE on DATA receipt (see `byte_faithful_h2_forward.ex`
  `replenish_recv_window/4` and the equivalent in
  `Streaming.H2ConnectionHolder.handle_frame/2` for the holder path).

  Both flavours are exercised:

    * `:h2c` — cleartext HTTP/2 prior-knowledge to the proxy. Mint
      sends absolute-URI in `:path`, which trips
      `Http2Handler.absolute_uri_path?/1` and routes the request
      through the **legacy parse-and-reserialize** H2 codec.
    * `:http2` — TLS h2 inside a CONNECT-MITM tunnel. Mint sends
      relative path (post-CONNECT). When `streaming_h2_via_holder` is
      enabled, this routes through the **streaming holder codec**
      (`H2HolderCodec` + `H2ConnectionHolder`); otherwise it falls
      back to the legacy codec just like the `:h2c` case. Either way
      the test must observe correct end-to-end byte forwarding.

  Sizes are chosen to stress flow-control regimes:
    * 100 KB — first stream window (65 535 B) exhausted, one
      WINDOW_UPDATE round trip
    * 256 KB — ~4 windows; multiple round trips
    * 1 MB   — ~16 windows; sustained throughput

  This test MUST be run with the system test tenant configured for
  byte-faithful forwarding (`force_parse_reserialize = false`).

  Run with: `./system_test/run_system_test.sh system_test/byte_faithful_h2_large_download_test.exs`
  Requires: Proxy server running on port 8888.
  """

  use ExUnit.Case,
    async: false,
    parameterize: [
      # T074 dropped the `:h2c` parameterization: Mint h2c prior-knowledge sends
      # absolute-URI in `:path`, which the legacy parse-and-reserialize H2 path
      # used to service. With that path deleted, `Http2Handler.attempt_byte_faithful`
      # refuses absolute-URI requests outright (`:fallback_with_replay` →
      # `refuse_connection`), so this row could never reach the byte-faithful
      # holder. The TLS-via-CONNECT-MITM flavour exercises the same flow-control
      # regression coverage and remains the meaningful row.
      %{
        protocol: :http2,
        protocol_label: "h2 (TLS ALPN via CONNECT-MITM)",
        upstream_scheme: :https,
        ssl_skip_required?: true
      }
    ]

  require Logger

  @moduletag :system_test
  @moduletag :byte_faithful_h2

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.SystemTest.{ProtocolAssertion, ProtocolRequestHelper, SystemTestHelper}

  @test_timeout 60_000

  setup_all context do
    case SystemTestHelper.ResourceTracker.start_link() do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()

    unless proxy_running do
      raise "Proxy server must be running on port 8888 for system tests"
    end

    Authenticator.init_cache()

    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_inbound_protocol(tenant, :http2)
    {:ok, _} = SystemTestHelper.update_tenant_outbound_protocol(tenant, :http2)

    if context.ssl_skip_required? do
      {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])
    end

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_inbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_outbound_protocol(tenant, :http1)
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    :ok
  end

  setup context do
    server_opts =
      case context.upstream_scheme do
        :https -> [scheme: :https, http_server: {TestServer.HTTPServer.Bandit, []}]
        :http -> [scheme: :http, http_server: {TestServer.HTTPServer.Bandit, []}]
      end

    TestServer.start(server_opts)

    Process.sleep(100)

    %{tenant: SystemTestHelper.get_system_test_tenant()}
  end

  describe "large H2 downloads cross flow-control window boundaries" do
    for size <- [100_000, 256_000, 1_000_000] do
      @size size

      test "downloads #{@size} bytes end-to-end", %{
        tenant: tenant,
        protocol: protocol
      } do
        body = :crypto.strong_rand_bytes(@size)
        path = "/large-h2-#{@size}-#{System.unique_integer([:positive])}"

        TestServer.add(path,
          via: :get,
          to: fn conn ->
            conn
            |> Plug.Conn.put_resp_content_type("application/octet-stream")
            |> Plug.Conn.send_resp(200, body)
          end
        )

        test_id = "h2-large-#{@size}-#{System.unique_integer([:positive])}"

        {:ok, response, ^test_id} =
          ProtocolRequestHelper.make_request(
            protocol: protocol,
            method: :get,
            url: TestServer.url(path),
            test_id: test_id,
            timeout: @test_timeout
          )

        assert response.status == 200,
               "Expected 200 for #{@size}-byte download, got #{response.status}"

        assert byte_size(response.body) == @size,
               "Body size mismatch: expected #{@size}, got #{byte_size(response.body)} " <>
                 "(stall after one stream window is the classic symptom)"

        assert response.body == body, "Body bytes diverge from upstream-served payload"

        exchange = SystemTestHelper.wait_for_exchange_by_test_id(tenant.id, test_id)
        assert exchange != nil, "Exchange not recorded for #{test_id}"

        ProtocolAssertion.assert_protocol_used(exchange, "HTTP/2", field: :client_protocol)
      end
    end
  end
end

ExUnit.run()
