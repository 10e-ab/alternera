defmodule Alternera.Integration.ReverseProxyH2Test do
  @moduledoc """
  T010 — Reverse-proxy HTTP/2 ingress + bridging integration tests.

  Contract: `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`
    - TLS handshake: SNI selects site cert; ALPN offers h2.
    - H2 stream `:authority` mismatch vs the SNI site → per-stream refusal
      (RST_STREAM or 421-style response); the connection may continue for
      valid streams (FR-003).
    - H2 client ↔ H1 upstream bridged per existing bridging behavior (FR-022):
      the upstream here is a raw, HTTP/1.1-only TCP server, so a successful
      H2 request proves the bridge.
    - Every proxied request → recorded `http_exchange` (FR-024).

  TDD (Phase 3.2): written BEFORE the reverse ingress exists. Fixture helpers
  live in `Alternera.ReverseProxyTestHelpers` (authored concurrently in
  test/support/). Until Phase 3.3 lands these tests are expected to FAIL at
  runtime — they must compile standalone and assert the final contract.
  """

  # async: false — the DataCase sandbox must run in SHARED mode so the reverse
  # listener's handler/recorder processes can reach Repo + TrafficRepo.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Bitwise
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.SecureIngressTestHelpers, only: [without_ssrf_allowlist: 1]
  import Alternera.TestHelpers

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.JwtTestHelpers
  alias Alternera.Pipelines
  alias Alternera.Pipelines.ClientLimitsRingPeer
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ClientLimits
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.JwtSignIn
  alias Alternera.Proxy.Streaming.H2FrameRouter
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.SecureIngressTestHelpers
  alias Alternera.Test.MtlsFixtures
  alias Alternera.Test.StubInternalHttpClient, as: Stub
  alias Alternera.TrafficRepo

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  setup do
    # reverse_proxy_enabled tenant (gating layer 3) via :update_reverse_proxy.
    tenant =
      RP.create_reverse_tenant!(%{name: "Reverse H2 #{System.unique_integer([:positive])}"})

    upstream_a = start_h1_upstream("bridged-h1-body-a")
    upstream_b = start_h1_upstream("bridged-h1-body-b")

    host_a = RP.unique_hostname("h2-a")
    host_b = RP.unique_hostname("h2-b")

    {cert_a, _fixture_a} = RP.create_server_certificate!(tenant, hostname: host_a)
    {cert_b, _fixture_b} = RP.create_server_certificate!(tenant, hostname: host_b)

    site_a =
      RP.create_reverse_site!(tenant,
        hostnames: [host_a],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: upstream_a.port,
        server_certificate_id: cert_a.id
      )

    site_b =
      RP.create_reverse_site!(tenant,
        hostnames: [host_b],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: upstream_b.port,
        server_certificate_id: cert_b.id
      )

    # Enables the installation flag and binds both ports.
    %{tls_port: tls_port} = RP.start_reverse_listeners!()

    on_exit(fn ->
      :gen_tcp.close(upstream_a.listener)
      :gen_tcp.close(upstream_b.listener)
    end)

    %{
      tenant: tenant,
      tls_port: tls_port,
      host_a: host_a,
      host_b: host_b,
      site_a: site_a,
      site_b: site_b,
      upstream_a: upstream_a,
      upstream_b: upstream_b
    }
  end

  describe "ConnectionTracker classification" do
    # Same defect as the H1 door: the Listener's `:pending` row was never
    # promoted, so the shutdown coordinator force-killed h2 reverse connections
    # in phase 1 instead of sending them `:graceful_shutdown` (GOAWAY + drain).
    test "a dispatched h2 connection is tracked as :http2 with a message target", ctx do
      ConnectionTracker.init_table()
      before = MapSet.new(:ets.tab2list(:proxy_connections), fn {id, _, _, _, _} -> id end)

      {sock, _ps} = h2_connect(ctx.tls_port, ctx.host_a)

      row =
        assert_eventually(fn ->
          new_rows =
            Enum.reject(:ets.tab2list(:proxy_connections), fn {id, _, _, _, _} ->
              id in before
            end)

          assert [row] = new_rows,
                 "expected exactly one new tracked connection, got #{inspect(new_rows)}"

          row
        end)

      assert {_conn_id, pid, _last_activity, :http2, {:http2, target_pid}} = row
      assert target_pid == pid
      assert Process.alive?(pid)

      :ssl.close(sock)
    end
  end

  describe "H2 ingress bridging to an HTTP/1.1-only upstream" do
    test "request over ALPN-negotiated h2 succeeds and answers on the same stream", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-bridge"},
          {"user-agent", "reverse-h2-integration-test"}
        ])

      {status, body, _ps, _pair} = read_response(sock, ps, pair, 1)

      assert status == "200",
             "expected 200 from the H2->H1 bridge, got #{inspect(status)}"

      assert body == "bridged-h1-body-a",
             "response body must be the HTTP/1.1 upstream's body, got: #{inspect(body)}"

      # The upstream is HTTP/1.1-only, so a successful round trip proves the
      # H2-in / H1-out bridge ran. It must have been contacted exactly once.
      assert :counters.get(ctx.upstream_a.hits, 1) == 1

      :ssl.close(sock)

      # FR-024: the proxied request is recorded as an http_exchange under the
      # site's tenant.
      assert_eventually(
        fn ->
          rows =
            exchange_rows(ctx.tenant.id, "/h2-bridge", "method, url, auth_method, client_id")

          assert [[method, url, auth_method, client_id] | _] = rows,
                 "expected a recorded http_exchange for /h2-bridge"

          assert method == "GET"
          assert url =~ "/h2-bridge"
          # This request signed in as no client; the row names the site door,
          # as the HTTP/1.1 reverse path does.
          assert auth_method == "reverse_site"
          assert client_id == nil
        end,
        timeout: 10_000
      )
    end

    test "the bridge dials through the site's own pool, at the site's size", ctx do
      RP.update_reverse_site!(ctx.site_a, %{upstream_pool_size: 5})
      RP.refresh_site_cache()

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-site-pool"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"
      :ssl.close(sock)

      assert {:site, ctx.site_a.id, 5} in RP.reverse_site_pool_classes(ctx.tenant.id)
    end
  end

  describe "test-control headers from a reverse client" do
    test "a CREATE header over h2 creates no test", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-ctl-create"},
          {"alternera-test-id", "rev-client"},
          {"alternera-test-create", "true"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"
      :ssl.close(sock)

      # The header would have acted when the stream ended; the test it would
      # have written follows within moments.
      Process.sleep(1_500)

      assert Ash.read!(Alternera.Testing.Test, authorize?: false, tenant: ctx.tenant.id) ==
               []
    end
  end

  describe "forwarded headers (forward_headers: true)" do
    # The H2 door carries its own forwarded-header injection
    # (`inject_reverse_forwarded_headers/4` in H2HolderCodec), separate from
    # H1PoolForwarder's line-based copy. It had no coverage, so a divergence
    # between the two would go unnoticed. These pin it against the same
    # contract the H1 door's tests pin.
    # REV-6 of docs/PROXY_SECURITY_REVIEW.md: the chain used to be appended to.
    test "a client's forwarded headers are replaced by what the proxy saw", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-fwd-chain"},
          {"x-forwarded-for", "203.0.113.7"},
          {"x-forwarded-for", "203.0.113.8"},
          {"forwarded", "for=203.0.113.7;proto=http"},
          {"x-real-ip", "203.0.113.7"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000

      values = fn lname ->
        for line <- String.split(head, "\r\n"),
            [k, v] <- [String.split(line, ":", parts: 2)],
            String.downcase(String.trim(k)) == lname,
            do: String.trim(v)
      end

      assert values.("x-forwarded-for") == ["127.0.0.1"],
             "H2 door must replace the forwarded chain. Head:\n#{head}"

      assert values.("forwarded") == []
      assert values.("x-real-ip") == []

      :ssl.close(sock)
    end

    # An upstream that maps headers to CGI variables reads `x_forwarded_for`
    # as `x-forwarded-for`: the twins leave with the client's own copies.
    test "the `_` and `.` twins of the forwarded headers never reach the upstream", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-fwd-twins"},
          {"x_forwarded_for", "10.0.0.1"},
          {"x.forwarded.proto", "http"},
          {"x_real_ip", "10.0.0.1"},
          {"x_kept", "1"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000
      names = for line <- String.split(head, "\r\n"), do: line |> String.split(":") |> hd()

      refute "x_forwarded_for" in names
      refute "x.forwarded.proto" in names
      refute "x_real_ip" in names
      assert "x_kept" in names
      assert raw_head_value(head, "x-forwarded-for") == "127.0.0.1"

      :ssl.close(sock)
    end

    test "the client's other forwarding headers and a header's twin never reach the upstream",
         ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-fwd-family"},
          {"x-forwarded-prefix", "//evil.example"},
          {"x-original-url", "/admin"},
          {"x-tenant", "a"},
          {"x_tenant", "b"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000
      names = for line <- String.split(head, "\r\n"), do: line |> String.split(":") |> hd()

      refute "x-forwarded-prefix" in names
      refute "x-original-url" in names
      refute "x_tenant" in names
      assert raw_head_value(head, "x-tenant") == "a"

      :ssl.close(sock)
    end

    test "injects the forwarded trio when the client sent none", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-fwd-trio"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000

      assert raw_head_value(head, "x-forwarded-for") == "127.0.0.1"
      # Inbound leg is TLS here, so the asserted proto is the LISTENER's.
      assert raw_head_value(head, "x-forwarded-proto") == "https"
      assert raw_head_value(head, "x-forwarded-host") == ctx.host_a

      :ssl.close(sock)
    end
  end

  # No step and no upstream sees them, and the monitor still has to answer
  # who sent `x-original-url: /admin`: the exchange records them apart
  # (`http_exchanges.dropped_request_headers`), whatever became of the
  # stream. The H2 door's own carrier: the stream's arrival and pending meta.
  describe "the recording of the forwarding headers a site dropped" do
    @dropped %{"x-forwarded-prefix" => "//evil.example", "x-original-url" => "/admin"}

    defp spoofed_get(ctx, path, extra \\ []) do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(
          sock,
          pair,
          1,
          [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path},
            {"x-forwarded-prefix", "//evil.example"},
            {"x-original-url", "/admin"},
            {"x-kept", "1"}
          ] ++ extra
        )

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)
      status
    end

    defp refute_recorded_as_sent(headers) do
      names = for {name, _value} <- headers || %{}, do: String.downcase(name)
      refute "x-forwarded-prefix" in names
      refute "x-original-url" in names
    end

    test "a stream no pipeline changed", ctx do
      assert spoofed_get(ctx, "/h2-dropped-plain") == "200"

      row = RP.await_recorded_exchange(ctx.tenant.id, "/h2-dropped-plain")

      assert row.dropped_request_headers == @dropped
      refute_recorded_as_sent(row.request_headers)
      # No pipeline changed the head: the drop alone leaves no original.
      assert row.original_request == nil
    end

    test "a stream a step changed: the head before the pipelines is without them", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "prefix for the upstream",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        continue: true,
        on_receive: [
          %{
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "to" => %{"in" => "request_headers", "name" => "X-Forwarded-Prefix"},
                  "value" => "/shop"
                }
              ]
            }
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        path = "/h2-dropped-step-#{System.unique_integer([:positive])}"
        assert spoofed_get(ctx, path) == "200"

        row = RP.await_recorded_exchange(ctx.tenant.id, path)

        assert row.dropped_request_headers == @dropped
        assert %{"headers" => original} = row.original_request
        refute_recorded_as_sent(original)

        # The step's own header is the forwarded one.
        assert [{_name, "/shop"}] =
                 Enum.filter(row.request_headers, fn {name, _value} ->
                   String.downcase(name) == "x-forwarded-prefix"
                 end)
      end)
    end

    test "a stream a pipeline answered", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answer",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        on_receive: [
          %{
            "plugin" => "respond",
            "settings" => %{"status" => 418, "body" => "short", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert_eventually(fn ->
        path = "/h2-dropped-answered-#{System.unique_integer([:positive])}"
        assert spoofed_get(ctx, path) == "418"

        row = RP.await_recorded_exchange(ctx.tenant.id, path)
        assert row.status == 418
        assert row.dropped_request_headers == @dropped
        refute_recorded_as_sent(row.request_headers)
      end)
    end

    test "a stream the door refused", ctx do
      assert spoofed_get(ctx, "/h2-dropped-refused", [{"alternera-hops", "8"}]) == "508"

      row = RP.await_recorded_exchange(ctx.tenant.id, "/h2-dropped-refused")
      assert row.status == 508
      assert row.dropped_request_headers == @dropped
      refute_recorded_as_sent(row.request_headers)
    end

    test "a site that does not state the forwarded headers drops and records none", ctx do
      RP.update_reverse_site!(ctx.site_a, %{forward_headers: false})
      RP.refresh_site_cache()

      assert spoofed_get(ctx, "/h2-dropped-off") == "200"

      row = RP.await_recorded_exchange(ctx.tenant.id, "/h2-dropped-off")
      assert row.dropped_request_headers == nil
      assert row.request_headers["x-original-url"] == "/admin"
    end
  end

  # F14: the round count (`Proxy.Hops`) at the H2 door.
  describe "the round count (alternera-hops)" do
    test "a stream goes upstream with its count plus one", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-hops"},
          {"alternera-hops", "2"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000
      assert raw_head_value(head, "alternera-hops") == "3"

      :ssl.close(sock)
    end

    test "a stream that has been round the proxy 8 times is 508, never sent", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-hops-loop"},
          {"alternera-hops", "8"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "508"
      refute_receive {:upstream_h1_head, _head}, 200

      :ssl.close(sock)
    end
  end

  # F9 over HTTP/2, as on HTTP/1.1: `:path` is normalised at arrival and a
  # path still ambiguous is answered 400 (not reset), never sent upstream.
  describe "a :path an upstream may read as another one" do
    test "is 400, never sent upstream", ctx do
      for path <- ["/x/../admin", "/x%2F..%2Fadmin", "/a%5Cb"] do
        {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
        pair = H2HpackCodecPair.new(4096, 4096)

        pair =
          send_request(sock, pair, 1, [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path}
          ])

        {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
        assert status == "400", path
        :ssl.close(sock)
      end

      refute_receive {:upstream_h1_head, _head}, 200
    end

    test "an escaped unreserved character goes upstream decoded", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/%7Euser/%61?x=%61"}
        ])

      {status, _body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert status == "200"

      assert_receive {:upstream_h1_head, head}, 10_000
      assert head |> String.split("\r\n") |> hd() == "GET /~user/a?x=%61 HTTP/1.1"

      :ssl.close(sock)
    end
  end

  # F14 on the direct H2→H2 holder (`apply_reverse_hops/3`): a site whose
  # upstream speaks HTTP/2 over TLS is not bridged, so the count goes in the
  # holder's header list. The upstream echoes the protocol it was spoken to
  # in, which tells the holder from the H2→H1 bridge.
  describe "the round count toward an HTTP/2 upstream" do
    setup ctx do
      upstream_port = start_hops_h2_upstream!()
      host = RP.unique_hostname("h2-hops-h2")
      {cert, _fixture} = RP.create_server_certificate!(ctx.tenant, hostname: host)

      site =
        RP.create_reverse_site!(ctx.tenant,
          hostnames: [host],
          upstream_scheme: :https,
          upstream_host: "127.0.0.1",
          upstream_port: upstream_port,
          server_certificate_id: cert.id
        )

      # The upstream's certificate is self-signed for no name.
      SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{ssl_verification_mode: :verify_none})
      RP.refresh_site_cache()
      %{h2_host: host, h2_site: site}
    end

    test "a stream goes upstream with its count plus one", ctx do
      assert {"200", "HTTP/2 3"} = hops_h2_get(ctx, "/h2-h2-hops", "2")
      assert_received {:hops_upstream, "HTTP/2", ["3"]}
    end

    test "a step that sets the count lowers it by nothing", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "reset the round count",
        host_pattern: ctx.h2_host,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "headers", "set" => %{"alternera-hops" => "0"}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      assert {"200", "HTTP/2 3"} = hops_h2_get(ctx, "/h2-h2-step-hops", "2")
      assert {"508", _body} = hops_h2_get(ctx, "/h2-h2-step-hops-loop", "8")
      assert_received {:hops_upstream, "HTTP/2", ["3"]}
      refute_receive {:hops_upstream, _protocol, _values}, 200
    end

    test "a stream that has been round the proxy 8 times is 508, never sent", ctx do
      assert {"508", _body} = hops_h2_get(ctx, "/h2-h2-hops-loop", "8")
      refute_receive {:hops_upstream, _protocol, _values}, 200
    end

    test "a site that sends the correlation header adds the exchange's id", ctx do
      RP.set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      RP.update_reverse_site!(ctx.h2_site, %{send_correlation_id: true})

      assert {"200", _body} = hops_h2_get(ctx, "/h2-h2-correlation", "2")
      assert_received {:h2_upstream_headers, headers}

      row = RP.await_recorded_exchange(ctx.tenant.id, "/h2-h2-correlation")
      assert for({"x-correlation-id", v} <- headers, do: v) == [row.id]
      assert row.correlation_id == row.id
    end

    # The holder opens its own recording, apart from the bridge's.
    test "the forwarding headers the site dropped are recorded", ctx do
      spoofed = [{"x-forwarded-prefix", "//evil.example"}, {"x-original-url", "/admin"}]
      assert {"200", "HTTP/2 3"} = hops_h2_get(ctx, "/h2-h2-dropped", "2", spoofed)

      row = RP.await_recorded_exchange(ctx.tenant.id, "/h2-h2-dropped")

      assert row.dropped_request_headers ==
               %{"x-forwarded-prefix" => "//evil.example", "x-original-url" => "/admin"}

      refute Map.has_key?(row.request_headers, "x-original-url")
    end
  end

  describe "trace and timing headers" do
    # The H2 door's own copy (`apply_reverse_trace_headers/3`,
    # `put_server_timing/3` in H2HolderCodec), on the H2→H1 bridge leg this
    # plain-HTTP upstream takes.
    test "a site with all three on starts a trace, states the arrival and times the response",
         ctx do
      RP.update_reverse_site!(ctx.site_a, %{
        send_traceparent: true,
        send_request_start: true,
        send_server_timing: true
      })

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-trace"},
          {"x-request-start", "t=1"}
        ])

      {status, headers, _ps, _pair} = read_response_head(sock, ps, pair, 1)
      assert status == "200"

      assert [timing] = for({"server-timing", v} <- headers, do: v)
      assert timing =~ ~r/^alternera-total;dur=\d+\.\d{3}, /
      assert timing =~ ~r/alternera-upstream;dur=\d+\.\d{3}$/

      assert_receive {:upstream_h1_head, head}, 10_000

      assert ["00", trace, parent, "01"] =
               head |> raw_head_value("traceparent") |> String.split("-")

      assert parent == binary_part(trace, 16, 16)
      assert "t=" <> micros = raw_head_value(head, "x-request-start")
      assert String.to_integer(micros) > 1

      :ssl.close(sock)
    end

    test "a Configuration step turns Server-Timing on for a site that has it off", ctx do
      assert [timing] = server_timing_with_step(ctx, true)
      assert timing =~ ~r/^alternera-total;dur=\d+\.\d{3}, /
      assert timing =~ ~r/alternera-upstream;dur=\d+\.\d{3}$/
    end

    test "a Configuration step turns Server-Timing off for a site that has it on", ctx do
      RP.update_reverse_site!(ctx.site_a, %{send_server_timing: true})
      assert server_timing_with_step(ctx, false) == []
    end

    test "a client's traceparent goes as it came", ctx do
      RP.update_reverse_site!(ctx.site_a, %{send_traceparent: true})
      client = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-trace-client"},
          {"traceparent", client}
        ])

      {status, headers, _ps, _pair} = read_response_head(sock, ps, pair, 1)
      assert status == "200"
      refute List.keymember?(headers, "server-timing", 0)

      assert_receive {:upstream_h1_head, head}, 10_000
      assert raw_head_value(head, "traceparent") == client

      :ssl.close(sock)
    end
  end

  describe "the correlation header" do
    # The H2 door's own copy (`put_reverse_correlation_id/3`), on the H2→H1
    # bridge leg this plain-HTTP upstream takes.
    setup ctx do
      RP.set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      RP.update_reverse_site!(ctx.site_a, %{send_correlation_id: true})
      :ok
    end

    defp correlated_get(ctx, path, extra) do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)

      pair =
        send_request(
          sock,
          H2HpackCodecPair.new(4096, 4096),
          1,
          [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path}
          ] ++ extra
        )

      {status, _headers, _ps, _pair} = read_response_head(sock, ps, pair, 1)
      assert status == "200"
      assert_receive {:upstream_h1_head, head}, 10_000
      :ssl.close(sock)

      refute head =~ ~r/x_correlation_id/i
      {raw_head_value(head, "x-correlation-id"), RP.await_recorded_exchange(ctx.tenant.id, path)}
    end

    test "is added with the exchange's id, which the row records", ctx do
      {sent, row} = correlated_get(ctx, "/h2-correlation-added", [{"x_correlation_id", "abc"}])
      assert sent == row.id
      assert row.correlation_id == row.id
    end

    test "goes as the client sent it, and the row records that", ctx do
      {sent, row} = correlated_get(ctx, "/h2-correlation-client", [{"x-correlation-id", "abc"}])
      assert sent == "abc"
      assert row.correlation_id == "abc"
    end
  end

  # A site's upstream is configuration, so its dial skips the client-SSRF
  # guard. A `rewrite_host` rule wins over that upstream, as it does on the
  # HTTP/1.1 door, and its target is not the site's configuration: it is
  # dialed under the guard, as it is on the forward door.
  describe "a rule that rewrites the target of a reverse request" do
    setup ctx do
      rule_target = start_h1_upstream("rule-target-body")
      on_exit(fn -> :gen_tcp.close(rule_target.listener) end)

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "h2 site -> another loopback port",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{rule_target.port}"},
          # The client spoke https to this door; the rule target is plaintext.
          %{"type" => "protocol", "target_protocol" => "http"}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{rule_target: rule_target}
    end

    test "is dialed under the SSRF guard", ctx do
      # Guarded first: the guard runs at connect, and an allowed request
      # would leave a pooled connection for the next one to reuse.
      # The H2->H1 bridge (this upstream is plaintext HTTP/1.1) refuses a
      # failed dial with RST_STREAM; the H2 holder path answers 502 instead.
      without_ssrf_allowlist(fn ->
        {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
        pair = H2HpackCodecPair.new(4096, 4096)

        _pair =
          send_request(sock, pair, 1, [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", "/guarded"}
          ])

        assert {{:rst_stream, 1, _code}, _ps} = recv_content_frame(sock, ps)
        :ssl.close(sock)
      end)

      assert :counters.get(ctx.rule_target.hits, 1) == 0

      # The bridge resets instead of answering, but the row still says the
      # address was refused, which the monitor's note keys on.
      assert_eventually(fn ->
        assert [["proxy_refused", "refused_address", "not_called"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/guarded",
                   "termination, termination_reason, upstream"
                 )
      end)

      # With loopback allowlisted (the test configuration) the rule's target
      # is reached: the rule matches and wins over the site's upstream.
      assert {"200", "rule-target-body"} = h2_get(ctx.tls_port, ctx.host_a, "/allowed")
      assert :counters.get(ctx.rule_target.hits, 1) == 1
      assert :counters.get(ctx.upstream_a.hits, 1) == 0
    end
  end

  # A step that changes the scheme alone (a `protocol` rewrite on a request
  # whose `:authority` names a port that is not the scheme's default, so the
  # port stays) does not move the target: the site's upstream is dialed, with
  # the scheme the step set, as on the HTTP/1.1 door. The site's upstream here
  # is configured as https but speaks plaintext, so only a dial that takes the
  # step's scheme reaches it.
  describe "a rule that changes only the scheme of a reverse stream" do
    setup ctx do
      host = RP.unique_hostname("h2-scheme-only")
      {cert, _fixture} = RP.create_server_certificate!(ctx.tenant, hostname: host)
      plain = start_h1_upstream("scheme-only-plain-body")
      on_exit(fn -> :gen_tcp.close(plain.listener) end)

      RP.create_reverse_site!(ctx.tenant,
        hostnames: [host],
        upstream_scheme: :https,
        upstream_host: "127.0.0.1",
        upstream_port: plain.port,
        server_certificate_id: cert.id
      )

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "h2 scheme only -> http",
        host_pattern: host,
        enabled: true,
        priority: 10,
        request_transformations: [%{"type" => "protocol", "target_protocol" => "http"}]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{scheme_host: host, plain: plain}
    end

    test "dials the site's upstream with the scheme the step set", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.scheme_host)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", "#{ctx.scheme_host}:#{ctx.tls_port}"},
          {":path", "/scheme-only"}
        ])

      {status, body, _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)

      assert {status, body} == {"200", "scheme-only-plain-body"}
      assert :counters.get(ctx.plain.hits, 1) == 1
    end
  end

  # Rules match the scheme the client reached the site over. `:scheme` is the
  # client's to write, and matched on as written, an `http` claim over the
  # TLS listener skipped every rule written for https (and was recorded, and
  # forwarded, as http).
  describe "the scheme a reverse stream is matched on" do
    setup ctx do
      rule_target = start_h1_upstream("https-rule-body")
      on_exit(fn -> :gen_tcp.close(rule_target.listener) end)

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "https requests only",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "scheme", "value" => "https"}],
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{rule_target.port}"},
          %{"type" => "protocol", "target_protocol" => "http"}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{rule_target: rule_target}
    end

    test "is the listener's, whatever :scheme says", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "http"},
          {":authority", ctx.host_a},
          {":path", "/claimed-plaintext"}
        ])

      {status, body, _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)

      assert {status, body} == {"200", "https-rule-body"}
      assert :counters.get(ctx.rule_target.hits, 1) == 1

      assert_eventually(fn ->
        assert [[url]] = exchange_rows(ctx.tenant.id, "/claimed-plaintext", "url")
        assert String.starts_with?(url, "https://")
      end)
    end
  end

  # A rule that leaves the target alone still has the `:authority` rebuilt
  # from the rule engine's request, which drops a default port. The rebuilt
  # text then differs from the client's, and that alone must not count as a
  # rule having moved the dial.
  describe "a rule that does not rewrite the target" do
    setup ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "h2 site, header only",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        request_transformations: [
          %{"type" => "headers", "add" => %{"x-rule-ran" => "1"}}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      :ok
    end

    test "leaves the dial on the site's upstream when :authority names the default port",
         ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a <> ":443"},
          {":path", "/default-port"}
        ])

      assert {"200", "bridged-h1-body-a", _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)

      # The rule matched: its header reached the site's upstream.
      assert_receive {:upstream_h1_head, head}, 10_000
      assert raw_head_value(head, "x-rule-ran") == "1"
    end
  end

  # A site's upstream is what a tenant admin typed. A loopback or private
  # upstream is for the installation's allowlist to admit; without it the
  # dial is refused, as a client's target would be.
  describe "the site's own upstream" do
    test "on loopback is dialed only when the SSRF allowlist admits it", ctx do
      # Refused first, for the reason given above; the bridge refuses a
      # failed dial with RST_STREAM here too.
      without_ssrf_allowlist(fn ->
        {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
        pair = H2HpackCodecPair.new(4096, 4096)

        _pair =
          send_request(sock, pair, 1, [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", "/site-upstream"}
          ])

        assert {{:rst_stream, 1, _code}, _ps} = recv_content_frame(sock, ps)
        :ssl.close(sock)
      end)

      assert :counters.get(ctx.upstream_a.hits, 1) == 0

      assert_eventually(fn ->
        assert [["proxy_refused", "refused_address", "not_called"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/site-upstream",
                   "termination, termination_reason, upstream"
                 )
      end)

      assert {"200", "bridged-h1-body-a"} =
               h2_get(ctx.tls_port, ctx.host_a, "/site-upstream")

      assert :counters.get(ctx.upstream_a.hits, 1) == 1
    end
  end

  describe ":authority routing and per-stream mismatch refusal" do
    test "stream naming a different site than the SNI is refused; the connection survives",
         ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      # Stream 1 — valid: :authority matches the SNI-selected site.
      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/valid-before"},
          {"user-agent", "reverse-h2-integration-test"}
        ])

      {status, body, ps, pair} = read_response(sock, ps, pair, 1)
      assert status == "200"
      assert body == "bridged-h1-body-a"

      hits_b_before = :counters.get(ctx.upstream_b.hits, 1)

      # Stream 3 — :authority names site B while the connection's SNI selected
      # site A. Per contract this exact stream is refused (RST_STREAM or a
      # 421-style response) and site B's upstream is never contacted.
      pair =
        send_request(sock, pair, 3, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_b},
          {":path", "/cross-site"},
          {"user-agent", "reverse-h2-integration-test"}
        ])

      {ps, pair} = expect_stream_refusal(sock, ps, pair, 3)

      assert :counters.get(ctx.upstream_b.hits, 1) == hits_b_before,
             "the mismatched site's upstream must never be contacted (FR-003)"

      # Stream 5 — the SAME connection must still serve valid streams.
      pair =
        send_request(sock, pair, 5, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/valid-after"},
          {"user-agent", "reverse-h2-integration-test"}
        ])

      {status, body, _ps, _pair} = read_response(sock, ps, pair, 5)

      assert status == "200",
             "a valid stream after a per-stream refusal must still be served"

      assert body == "bridged-h1-body-a"

      :ssl.close(sock)
    end
  end

  # A site with no upstream: its pipelines answer, and a stream no pipeline
  # answered or moved to another host gets the proxy's own 404 on the
  # stream, recorded as `proxy_refused` / `no_upstream`. The connection
  # carries on for the next stream.
  describe "an answer-only site (no upstream)" do
    setup ctx do
      host = RP.unique_hostname("h2-answer-only")
      {cert, _fixture} = RP.create_server_certificate!(ctx.tenant, hostname: host)

      site =
        RP.create_reverse_site!(ctx.tenant,
          hostnames: [host],
          answer_only: true,
          server_certificate_id: cert.id
        )

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answer-only: respond",
        host_pattern: host,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/answered"}],
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{
              "status" => 200,
              "body" => "pipeline-answer",
              "content_type" => "text/plain"
            }
          }
        ]
      })

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answer-only: path-only rewrite",
        # Rewrites, then carries on (a Continue): to the moved host, or the 404.
        continue: true,
        host_pattern: host,
        enabled: true,
        priority: 20,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/path-only"}],
        request_transformations: [
          %{"type" => "rewrite_url", "target_url" => "https://#{host}/elsewhere"}
        ]
      })

      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "answer-only: moved",
        # Rewrites, then carries on (a Continue): to the moved host, or the 404.
        continue: true,
        host_pattern: host,
        enabled: true,
        priority: 30,
        conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/moved"}],
        request_transformations: [
          %{"type" => "rewrite_host", "target_host" => "127.0.0.1:#{ctx.upstream_a.port}"},
          %{"type" => "protocol", "target_protocol" => "http"}
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)
      %{answer_host: host, answer_site: site}
    end

    test "a pipeline's answer and the 404 carry a planned client's RateLimit fields", ctx do
      plan =
        Alternera.Accounts.UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "h2 local plan",
            rate_requests: 5,
            rate_per_seconds: 60
          },
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      RP.update_reverse_site!(ctx.answer_site, %{
        sign_in: :optional,
        anonymous_usage_plan_id: plan.id,
        rate_limit_fields: true
      })

      :ok = ClientLimits.Plans.load(ClientLimits.Plans.table(), ctx.tenant.id)
      on_exit(fn -> :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_}, :_}) end)

      on_exit(fn ->
        :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_, :_}, :_})
      end)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.answer_host)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path ->
        send_request(sock, pair, sid, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.answer_host},
          {":path", path}
        ])
      end

      pair = request.(pair, 1, "/answered")
      assert {"200", headers, ps, pair} = read_response_head(sock, ps, pair, 1)
      assert header_value(headers, "ratelimit-policy") == ~s("rate";q=5;w=60)
      assert header_value(headers, "ratelimit") =~ ~s("rate";r=4;)

      pair = request.(pair, 3, "/missed")
      assert {"404", headers, _ps, _pair} = read_response_head(sock, ps, pair, 3)
      assert header_value(headers, "ratelimit-policy") == ~s("rate";q=5;w=60)
      assert header_value(headers, "ratelimit") =~ ~s("rate";r=3;)
      :ssl.close(sock)
    end

    test "a pipeline answers, and a miss gets 404 on a connection that carries on", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.answer_host)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, method, path ->
        send_request(sock, pair, sid, [
          {":method", method},
          {":scheme", "https"},
          {":authority", ctx.answer_host},
          {":path", path}
        ])
      end

      pair = request.(pair, 1, "GET", "/missing-h2")
      assert {"404", "Not Found", ps, pair} = read_response(sock, ps, pair, 1)

      pair = request.(pair, 3, "GET", "/answered")
      assert {"200", "pipeline-answer", ps, pair} = read_response(sock, ps, pair, 3)

      pair = request.(pair, 5, "HEAD", "/missing-head")
      assert {"404", "", _ps, _pair} = read_response(sock, ps, pair, 5)

      :ssl.close(sock)

      assert :counters.get(ctx.upstream_a.hits, 1) == 0

      assert_eventually(fn ->
        assert [[404, "proxy_refused", "no_upstream", "not_called", nil]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/missing-h2",
                   "status_code, termination, termination_reason, upstream, outbound_connection_id"
                 )
      end)
    end

    test "a rewrite of the path alone is not a move: 404", ctx do
      assert {"404", "Not Found"} = h2_get(ctx.tls_port, ctx.answer_host, "/path-only")
      assert :counters.get(ctx.upstream_a.hits, 1) == 0
    end

    test "a rewrite to another host is dialed", ctx do
      assert {"200", "bridged-h1-body-a"} = h2_get(ctx.tls_port, ctx.answer_host, "/moved")
      assert :counters.get(ctx.upstream_a.hits, 1) == 1
    end
  end

  # API-key sign-in (`Proxy.ReverseSignIn`) is decided per stream: one
  # connection carries the streams of different clients. A stream that
  # signs in goes on without its key, carrying the client for the pipelines
  # and the recording; one that does not is answered 401 on the stream, and
  # the connection carries on.
  describe "a site that requires sign-in" do
    setup ctx do
      RP.update_reverse_site!(ctx.site_a, %{sign_in: :required})

      user =
        create_client(ctx.tenant, %{
          auth_methods: [:api_key, :jwt, :client_cert],
          groups: ["partners"],
          reverse_site_ids: [ctx.site_a.id]
        })

      key =
        Alternera.Accounts.ClientApiKey
        |> Ash.Changeset.for_create(:create, %{
          client_id: user.id,
          tenant_id: ctx.tenant.id,
          name: "h2 key"
        })
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

      %{user: user, key: key.__metadata__.plaintext_key}
    end

    test "each stream signs in on its own, on one connection", ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path, extra ->
        send_request(
          sock,
          pair,
          sid,
          [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path}
          ] ++ extra
        )
      end

      pair = request.(pair, 1, "/h2-no-key", [])
      assert {"401", headers, ps, pair} = read_response_head(sock, ps, pair, 1)
      assert header_value(headers, "www-authenticate") == ~s(Bearer realm="api")

      pair = request.(pair, 3, "/h2-signed-in", [{"authorization", "Bearer " <> ctx.key}])
      assert {"200", "bridged-h1-body-a", ps, pair} = read_response(sock, ps, pair, 3)
      assert_receive {:upstream_h1_head, head}, 2_000
      refute head =~ ctx.key
      refute String.downcase(head) =~ "authorization:"

      pair = request.(pair, 5, "/h2-bad-key", [{"authorization", "Bearer " <> ctx.key <> "x"}])
      assert {"401", _body, _ps, _pair} = read_response(sock, ps, pair, 5)

      :ssl.close(sock)

      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[401, "proxy_refused", "unauthenticated", "not_called"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-no-key",
                   "status_code, termination, termination_reason, upstream"
                 )

        assert [[200, "api_key", ^user_id, headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-signed-in",
                   "status_code, auth_method, client_id::text, request_headers::text"
                 )

        refute headers =~ ctx.key

        assert [[401, bad_headers]] =
                 exchange_rows(ctx.tenant.id, "/h2-bad-key", "status_code, request_headers::text")

        refute bad_headers =~ ctx.key
      end)
    end

    test "an existing client ID and secret signs a stream in, and is removed", ctx do
      RP.update_reverse_site!(ctx.site_a, %{sign_in_methods: [:client_secret]})
      secret = "s3cr3t-of-the-old-platform"

      ClientApiKey.add_existing!(
        %{
          client_id: ctx.user.id,
          tenant_id: ctx.tenant.id,
          name: "orders",
          existing_client_id: "orders-app",
          secret: secret
        },
        authorize?: false,
        tenant: ctx.tenant.id
      )

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, secret ->
        send_request(sock, pair, sid, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-pair"},
          {"client-id", "orders-app"},
          {"client-secret", secret}
        ])
      end

      pair = request.(pair, 1, secret)
      assert {"200", "bridged-h1-body-a", ps, pair} = read_response(sock, ps, pair, 1)
      assert_receive {:upstream_h1_head, head}, 2_000
      refute String.downcase(head) =~ "client-"

      pair = request.(pair, 3, "wrong-" <> secret)
      assert {"401", _body, _ps, _pair} = read_response(sock, ps, pair, 3)
      :ssl.close(sock)
    end

    test "a stream from outside its user's allowed networks gets 403", ctx do
      ctx.user
      |> Ash.Changeset.for_update(:update, %{allowed_networks: ["198.51.100.0/24"]})
      |> Ash.update!(authorize?: false)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-outside"},
          {"authorization", "Bearer " <> ctx.key}
        ])

      assert {"403", "Forbidden", _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)
      refute_receive {:upstream_h1_head, _head}, 200

      assert_eventually(fn ->
        assert [[403, "proxy_refused", "source_not_allowed", "not_called", headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-outside",
                   "status_code, termination, termination_reason, upstream, request_headers::text"
                 )

        refute headers =~ ctx.key
      end)
    end

    test "ten streams with keys that do not sign in block the address: 429, not a good key",
         ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path, extra ->
        send_request(
          sock,
          pair,
          sid,
          [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path}
          ] ++ extra
        )
      end

      pair = request.(pair, 1, "/h2-uncounted", [])
      assert {"401", _body, ps, pair} = read_response(sock, ps, pair, 1)
      assert AuthRateLimiter.get_failure_count("127.0.0.1") == 0

      {ps, pair} =
        Enum.reduce(1..10, {ps, pair}, fn n, {ps, pair} ->
          sid = 1 + 2 * n

          pair =
            request.(pair, sid, "/h2-guess", [{"authorization", "Bearer " <> ctx.key <> "x"}])

          assert {"401", _body, ps, pair} = read_response(sock, ps, pair, sid)
          {ps, pair}
        end)

      pair =
        request.(pair, 23, "/h2-blocked", [{"authorization", "Bearer " <> ctx.key <> "x"}])

      assert {"429", headers, ps, pair} = read_response_head(sock, ps, pair, 23)
      assert String.to_integer(header_value(headers, "retry-after")) in 1..60
      refute_receive {:upstream_h1_head, _}, 200

      # F47: every client behind a balancer shares its address; a good key
      # is no guess and still signs in while the address is blocked.
      pair =
        request.(pair, 25, "/h2-good-while-blocked", [{"authorization", "Bearer " <> ctx.key}])

      assert {"200", "bridged-h1-body-a", _ps, _pair} = read_response(sock, ps, pair, 25)
      :ssl.close(sock)

      key = AuthRateLimiter.site_key(ctx.site_a.id, "127.0.0.1")
      assert AuthRateLimiter.blocked?(key)
      refute AuthRateLimiter.blocked?("127.0.0.1")

      assert_eventually(fn ->
        assert [[429, "proxy_refused", "sign_in_blocked", "not_called", headers]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-blocked",
                   "status_code, termination, termination_reason, upstream, request_headers::text"
                 )

        refute headers =~ ctx.key
      end)
    end

    test "a client over its usage plan's rate gets 429 on the stream; one under it the fields",
         ctx do
      plan =
        Alternera.Accounts.UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: ctx.tenant.id, name: "h2 plan", rate_requests: 1, rate_per_seconds: 60},
          tenant: ctx.tenant.id
        )
        |> Ash.create!(authorize?: false)

      ctx.user
      |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant.id)
      |> Ash.update!(authorize?: false)

      RP.update_reverse_site!(ctx.site_a, %{rate_limit_fields: true})
      :ok = ClientLimits.Plans.load(ClientLimits.Plans.table(), ctx.tenant.id)
      on_exit(fn -> :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_}, :_}) end)

      on_exit(fn ->
        :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_, :_}, :_})
      end)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path ->
        send_request(sock, pair, sid, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", path},
          {"authorization", "Bearer " <> ctx.key}
        ])
      end

      pair = request.(pair, 1, "/h2-limited-ok")
      assert {"200", headers, ps, pair} = read_response_head(sock, ps, pair, 1)
      assert header_value(headers, "ratelimit-policy") == ~s("rate";q=1;w=60)
      assert header_value(headers, "ratelimit") =~ ~s("rate";r=0;)

      pair = request.(pair, 3, "/h2-limited-refused")
      assert {"429", headers, _ps, _pair} = read_response_head(sock, ps, pair, 3)
      assert String.to_integer(header_value(headers, "retry-after")) in 59..60
      :ssl.close(sock)

      assert_eventually(fn ->
        assert [[429, "proxy_refused", "rate_limited", "not_called"]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-limited-refused",
                   "status_code, termination, termination_reason, upstream"
                 )
      end)

      # Who the stream's client was and its plan (`Proxy.RecordedClient`),
      # on the passing and the refused stream alike.
      client = ["client:" <> ctx.user.id, ctx.user.display_name, plan.id]

      for path <- ["/h2-limited-ok", "/h2-limited-refused"] do
        assert_eventually(fn ->
          assert [^client] =
                   exchange_rows(
                     ctx.tenant.id,
                     path,
                     "client_ref, client_name, usage_plan_id::text"
                   )
        end)
      end
    end

    test "a client whose rate another node counts is checked in the stream's decision task",
         ctx do
      peer = start_rate_peer!()
      {_user, key, rate_key} = remote_planned_client!(ctx, peer)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path ->
        send_request(sock, pair, sid, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", path},
          {"authorization", "Bearer " <> key}
        ])
      end

      pair = request.(pair, 1, "/h2-remote-ok")
      assert {"200", headers, ps, pair} = read_response_head(sock, ps, pair, 1)
      assert header_value(headers, "ratelimit") =~ ~s("rate";r=0;)

      pair = request.(pair, 3, "/h2-remote-refused")
      assert {"429", headers, ps, pair} = read_response_head(sock, ps, pair, 3)
      assert String.to_integer(header_value(headers, "retry-after")) in 59..60

      # Counted on the peer, not here.
      assert [{^rate_key, _tat}] =
               :erpc.call(peer, :ets, :lookup, [ClientLimits.Rate.table(), rate_key])

      assert :ets.lookup(ClientLimits.Rate.table(), rate_key) == []

      # The owner hangs: the stream is answered from a count kept here,
      # starting at a full burst, after the owner's timeout.
      os_pid = :erpc.call(peer, :os, :getpid, [])
      signal_peer!(os_pid, "STOP")
      on_exit(fn -> signal_peer!(os_pid, "CONT") end)

      pair = request.(pair, 5, "/h2-remote-fallback")
      assert {"200", _headers, ps, pair} = read_response_head(sock, ps, pair, 5)
      assert [{^rate_key, _tat}] = :ets.lookup(ClientLimits.Rate.table(), rate_key)

      pair = request.(pair, 7, "/h2-remote-fallback-refused")
      assert {"429", _headers, _ps, _pair} = read_response_head(sock, ps, pair, 7)
      :ssl.close(sock)
    end

    test "a stream waiting on a slow rate owner holds no other stream of the connection",
         ctx do
      peer = start_rate_peer!()
      {_user, key, _rate_key} = remote_planned_client!(ctx, peer)

      # A wait long enough to see: inline, it would hold the stream after it.
      limits = Application.get_env(:alternera, :client_limits, [])

      Application.put_env(
        :alternera,
        :client_limits,
        Keyword.put(limits, :rate_owner_timeout_ms, 1_500)
      )

      on_exit(fn -> Application.put_env(:alternera, :client_limits, limits) end)

      os_pid = :erpc.call(peer, :os, :getpid, [])
      signal_peer!(os_pid, "STOP")
      on_exit(fn -> signal_peer!(os_pid, "CONT") end)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path, bearer ->
        send_request(sock, pair, sid, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", path},
          {"authorization", "Bearer " <> bearer}
        ])
      end

      started = System.monotonic_time(:millisecond)
      pair = request.(pair, 1, "/h2-slow-owner", key)
      # The setup's client has no plan.
      pair = request.(pair, 3, "/h2-beside-slow-owner", ctx.key)

      # Stream 3 is answered first, while stream 1 still waits on its owner.
      assert {"200", _headers, ps, pair} = read_response_head(sock, ps, pair, 3)
      assert System.monotonic_time(:millisecond) - started < 1_000

      assert {"200", _headers, _ps, _pair} = read_response_head(sock, ps, pair, 1)
      assert System.monotonic_time(:millisecond) - started >= 1_500
      :ssl.close(sock)
    end

    test "a pipeline matches the groups of the stream's client", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "partners answer",
        host_pattern: ctx.host_a,
        enabled: true,
        priority: 10,
        conditions: [%{"type" => "client_group", "value" => "partners"}],
        on_receive: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "partners", "content_type" => "text/plain"}
          }
        ]
      })

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-grouped"},
          {"authorization", "Bearer " <> ctx.key}
        ])

      assert {"200", "partners", _ps, _pair} = read_response(sock, ps, pair, 1)
      :ssl.close(sock)
    end

    test "an access block refuses another stream's client with 403, no fall-through", ctx do
      for {name, priority, attrs} <- [
            {"ops only", 10, %{access_groups: ["ops"]}},
            {"catch-all", 20, %{}}
          ] do
        insert_pipeline(
          Map.merge(attrs, %{
            tenant_id: ctx.tenant.id,
            name: name,
            host_pattern: ctx.host_a,
            enabled: true,
            priority: priority,
            on_receive: [
              %{
                "id" => "answer",
                "plugin" => "respond",
                "settings" => %{"status" => 200, "body" => name, "content_type" => "text/plain"}
              }
            ]
          })
        )
      end

      Pipelines.Engine.clear_cache(ctx.tenant.id)

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-access"},
          {"authorization", "Bearer " <> ctx.key}
        ])

      assert {"403", body, _ps, _pair} = read_response(sock, ps, pair, 1)
      assert body =~ "forbidden"
      refute body =~ "catch-all"
      :ssl.close(sock)
    end
  end

  # JWT and client-certificate sign-in (`Proxy.ReverseSignIn`) per stream,
  # as API keys above: a JWT stream signs in on its own, and a client
  # certificate, the connection's, signs in each stream of it.
  describe "a site that signs clients in with a JWT or a client certificate" do
    setup ctx do
      Stub.install()
      on_exit(fn -> JwtSignIn.clear() end)

      key = JwtTestHelpers.signing_key()
      issuer = JwtTestHelpers.create_issuer!(ctx.tenant)

      Stub.stub(fn _req ->
        {:ok, %{status: 200, headers: [], body: JwtTestHelpers.jwks_document([key])}}
      end)

      RP.update_reverse_site!(ctx.site_a, %{
        sign_in: :required,
        sign_in_methods: [:jwt, :client_certificate],
        trusted_issuer_ids: [issuer.id]
      })

      user =
        create_client(ctx.tenant, %{
          auth_methods: [:api_key, :jwt, :client_cert],
          reverse_site_ids: [ctx.site_a.id]
        })

      JwtTestHelpers.map_subject!(user, issuer, "h2-client")
      SecureIngressTestHelpers.register_cert!(ctx.tenant, user)
      SecureIngressTestHelpers.refresh_cert_store!()
      on_exit(fn -> SecureIngressTestHelpers.refresh_cert_store!() end)

      token =
        JwtTestHelpers.token(key, %{
          "iss" => issuer.issuer,
          "aud" => "orders-api",
          "sub" => "h2-client"
        })

      %{user: user, token: token}
    end

    test "a JWT stream signs in without its token; another on the connection is refused",
         ctx do
      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
      pair = H2HpackCodecPair.new(4096, 4096)

      request = fn pair, sid, path, extra ->
        send_request(
          sock,
          pair,
          sid,
          [
            {":method", "GET"},
            {":scheme", "https"},
            {":authority", ctx.host_a},
            {":path", path}
          ] ++ extra
        )
      end

      pair = request.(pair, 1, "/h2-jwt", [{"authorization", "Bearer " <> ctx.token}])
      assert {"200", "bridged-h1-body-a", ps, pair} = read_response(sock, ps, pair, 1)
      assert_receive {:upstream_h1_head, head}, 2_000
      refute String.downcase(head) =~ "authorization:"

      pair = request.(pair, 3, "/h2-no-jwt", [])
      assert {"401", headers, _ps, _pair} = read_response_head(sock, ps, pair, 3)

      assert header_value(headers, "www-authenticate") ==
               ~s(Bearer realm="api", ClientCertificate realm="api")

      :ssl.close(sock)
      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "jwt", ^user_id]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-jwt",
                   "status_code, auth_method, client_id::text"
                 )
      end)
    end

    test "a client certificate signs in every stream of its connection", ctx do
      fx = MtlsFixtures.fixtures()

      cert = [
        certs_keys: [%{cert: [fx.client.cert_der | fx.client.chain_ders], key: fx.client.key}]
      ]

      {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a, cert)
      pair = H2HpackCodecPair.new(4096, 4096)

      pair =
        send_request(sock, pair, 1, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-cert-1"}
        ])

      assert {"200", "bridged-h1-body-a", ps, pair} = read_response(sock, ps, pair, 1)

      pair =
        send_request(sock, pair, 3, [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.host_a},
          {":path", "/h2-cert-2"}
        ])

      assert {"200", "bridged-h1-body-a", _ps, _pair} = read_response(sock, ps, pair, 3)
      :ssl.close(sock)
      user_id = ctx.user.id

      assert_eventually(fn ->
        assert [[200, "client_certificate", ^user_id]] =
                 exchange_rows(
                   ctx.tenant.id,
                   "/h2-cert-2",
                   "status_code, auth_method, client_id::text"
                 )
      end)
    end
  end

  # ── recording helpers ────────────────────────────────────────────────────

  defp exchange_rows(tenant_id, url_fragment, cols) do
    sql = "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment <> "%"]) do
      {:ok, %{rows: rows}} ->
        rows

      {:error, _} ->
        # Treat query errors (e.g. a not-yet-migrated column) as "no rows yet"
        # so assert_eventually reports a clean assertion failure.
        []
    end
  end

  # ── raw HTTP/1.1-only upstream (bridge target + connect spy) ─────────────

  # Value of a header in a RAW request head (the upstream's bytes), by
  # lowercased name. `header_value/2` takes decoded H2 header lists instead.
  # The `server-timing` values on a stream a Configuration step matched.
  defp server_timing_with_step(ctx, value) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: "server timing",
      host_pattern: ctx.host_a,
      enabled: true,
      priority: 10,
      steps: [%{"plugin" => "configuration", "settings" => %{"send_server_timing" => value}}]
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)

    {sock, ps} = h2_connect(ctx.tls_port, ctx.host_a)
    pair = H2HpackCodecPair.new(4096, 4096)

    pair =
      send_request(sock, pair, 1, [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", ctx.host_a},
        {":path", "/h2-timing-step"}
      ])

    {status, headers, _ps, _pair} = read_response_head(sock, ps, pair, 1)
    assert status == "200"
    :ssl.close(sock)

    for {"server-timing", v} <- headers, do: v
  end

  defp raw_head_value(head, lname) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] -> if String.downcase(String.trim(k)) == lname, do: String.trim(v)
        _ -> nil
      end
    end)
  end

  defp start_h1_upstream(body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])
    # Each request head is reported to the test so forwarded-header injection
    # can be asserted on the bytes the upstream actually received.
    parent = self()

    spawn(fn -> h1_accept_loop(listener, hits, body, parent) end)

    %{listener: listener, port: port, hits: hits, body: body}
  end

  defp h1_accept_loop(listener, hits, body, parent) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> h1_serve_loop(s, body, parent)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        h1_accept_loop(listener, hits, body, parent)

      {:error, _} ->
        :ok
    end
  end

  defp h1_serve_loop(sock, body, parent) do
    case read_h1_request(sock, <<>>) do
      :closed ->
        :ok

      {:ok, head} ->
        send(parent, {:upstream_h1_head, head})

        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, body, parent)
    end
  end

  defp read_h1_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        rest_start = idx + 4
        rest = binary_part(acc, rest_start, byte_size(acc) - rest_start)
        cl = content_length_of(head)
        :ok = read_exact(sock, byte_size(rest), cl)
        {:ok, head}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_request(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end

  defp read_exact(_sock, have, want) when have >= want, do: :ok

  defp read_exact(sock, have, want) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, bytes} -> read_exact(sock, have + byte_size(bytes), want)
      {:error, _} -> :ok
    end
  end

  defp content_length_of(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  # ── H2-over-TLS client helpers ───────────────────────────────────────────

  defp h2_connect(tls_port, sni, ssl_opts \\ []) do
    {:ok, %{transport: :ssl, socket: sock}} =
      RP.open_tls_client(tls_port, sni: sni, alpn: ["h2"], ssl: ssl_opts)

    assert {:ok, "h2"} = :ssl.negotiated_protocol(sock),
           "the reverse TLS listener must negotiate h2 via ALPN"

    # Client connection preface + our (empty/default) SETTINGS.
    :ok = :ssl.send(sock, @h2_preface <> encode_frame(0x4, 0, 0, <<>>))

    ps = await_server_settings(sock, peer_state())

    # ACK the server's SETTINGS.
    :ok = :ssl.send(sock, encode_frame(0x4, 0x1, 0, <<>>))

    {sock, ps}
  end

  # One GET on a fresh connection; returns `{status, body}`.
  defp h2_get(tls_port, host, path) do
    {sock, ps} = h2_connect(tls_port, host)
    pair = H2HpackCodecPair.new(4096, 4096)

    pair =
      send_request(sock, pair, 1, [
        {":method", "GET"},
        {":scheme", "https"},
        {":authority", host},
        {":path", path}
      ])

    {status, body, _ps, _pair} = read_response(sock, ps, pair, 1)
    :ssl.close(sock)
    {status, body}
  end

  defp await_server_settings(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, false, _kw}, ps} -> ps
      {{:settings, true, _}, ps} -> await_server_settings(sock, ps)
      {{:window_update, _sid, _incr}, ps} -> await_server_settings(sock, ps)
      {{:ping, _ack, _}, ps} -> await_server_settings(sock, ps)
      {other, _ps} -> flunk("expected server SETTINGS, got: #{inspect(other)}")
    end
  end

  defp send_request(sock, pair, stream_id, headers) do
    {:ok, block, pair} = H2HpackCodecPair.encode(pair, headers)
    # HEADERS with END_STREAM | END_HEADERS.
    :ok = :ssl.send(sock, encode_frame(0x1, 0x1 ||| 0x4, stream_id, block))
    pair
  end

  defp read_response(sock, ps, pair, stream_id) do
    case recv_content_frame(sock, ps) do
      {{:headers, ^stream_id, end_stream?, true, block}, ps} ->
        {:ok, resp_headers, pair} = H2HpackCodecPair.decode(pair, block)
        status = header_value(resp_headers, ":status")

        if end_stream? do
          {status, "", ps, pair}
        else
          {body, ps} = drain_data(sock, ps, stream_id, <<>>)
          {status, body, ps, pair}
        end

      {other, _ps} ->
        flunk("expected response HEADERS on stream #{stream_id}, got: #{inspect(other)}")
    end
  end

  # `read_response/4` with the response head's fields instead of the body.
  defp read_response_head(sock, ps, pair, stream_id) do
    case recv_content_frame(sock, ps) do
      {{:headers, ^stream_id, end_stream?, true, block}, ps} ->
        {:ok, resp_headers, pair} = H2HpackCodecPair.decode(pair, block)
        ps = if end_stream?, do: ps, else: sock |> drain_data(ps, stream_id, <<>>) |> elem(1)
        {header_value(resp_headers, ":status"), resp_headers, ps, pair}

      {other, _ps} ->
        flunk("expected response HEADERS on stream #{stream_id}, got: #{inspect(other)}")
    end
  end

  defp drain_data(sock, ps, stream_id, acc) do
    case recv_content_frame(sock, ps) do
      {{:data, ^stream_id, true, data, _flow}, ps} ->
        {acc <> data, ps}

      {{:data, ^stream_id, false, data, _flow}, ps} ->
        drain_data(sock, ps, stream_id, acc <> data)

      # Trailers (HEADERS with END_STREAM) end the stream.
      {{:headers, ^stream_id, true, true, _block}, ps} ->
        {acc, ps}

      {other, _ps} ->
        flunk("unexpected frame while reading DATA: #{inspect(other)}")
    end
  end

  # Per contract, refusal is RST_STREAM *or* a 421-style response on the
  # refused stream. Both are accepted here.
  defp expect_stream_refusal(sock, ps, pair, stream_id) do
    case recv_content_frame(sock, ps) do
      {{:rst_stream, ^stream_id, _error_code}, ps} ->
        {ps, pair}

      {{:headers, ^stream_id, end_stream?, true, block}, ps} ->
        {:ok, resp_headers, pair} = H2HpackCodecPair.decode(pair, block)
        status = header_value(resp_headers, ":status")

        assert status == "421",
               "a cross-site :authority stream must be refused (RST or 421), got status #{inspect(status)}"

        ps =
          if end_stream? do
            ps
          else
            {_body, ps} = drain_data(sock, ps, stream_id, <<>>)
            ps
          end

        {ps, pair}

      {other, _ps} ->
        flunk("expected stream #{stream_id} refusal (RST_STREAM or 421), got: #{inspect(other)}")
    end
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn
      {^name, v} -> v
      _ -> nil
    end)
  end

  defp peer_state, do: %{router: H2FrameRouter.new(), pending: []}

  defp recv_one_frame(_sock, %{pending: [frame | rest]} = ps) do
    {frame, %{ps | pending: rest}}
  end

  defp recv_one_frame(sock, %{pending: []} = ps) do
    case :ssl.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(ps.router, bytes) do
          {:ok, frames, router} ->
            case frames do
              [f | rest] -> {f, %{ps | router: router, pending: rest}}
              [] -> recv_one_frame(sock, %{ps | router: router})
            end

          err ->
            raise "H2 frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "H2 frame recv failed: #{inspect(err)}"
    end
  end

  # Read the next *content* frame (HEADERS / DATA / RST_STREAM / GOAWAY),
  # transparently handling interleaved connection-management frames.
  defp recv_content_frame(sock, ps) do
    case recv_one_frame(sock, ps) do
      {{:settings, false, _kw}, ps} ->
        :ok = :ssl.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
        recv_content_frame(sock, ps)

      {{:settings, true, _}, ps} ->
        recv_content_frame(sock, ps)

      {{:window_update, _sid, _incr}, ps} ->
        recv_content_frame(sock, ps)

      {{:ping, false, payload}, ps} ->
        :ok = :ssl.send(sock, encode_frame(0x6, 0x1, 0, payload))
        recv_content_frame(sock, ps)

      {{:ping, true, _}, ps} ->
        recv_content_frame(sock, ps)

      other ->
        other
    end
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  # A client signed in by API key whose rate `peer` owns
  # (`ClientLimits.Rate.owner/1`), on a plan of one request a minute with
  # the RateLimit fields on at site A: `{user, key, rate_key}`.
  defp remote_planned_client!(ctx, peer) do
    bucket = "site:" <> ctx.site_a.id

    {user, key} =
      Enum.find_value(1..40, fn _ ->
        user =
          create_client(ctx.tenant, %{
            auth_methods: [:api_key],
            reverse_site_ids: [ctx.site_a.id]
          })

        if ClientLimits.Rate.owner({ctx.tenant.id, bucket, "client:" <> user.id}) == peer,
          do: {user, mint_api_key!(user, ctx.tenant)}
      end) || flunk("no client lands on #{peer}")

    plan =
      Alternera.Accounts.UsagePlan
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: ctx.tenant.id, name: "h2 remote", rate_requests: 1, rate_per_seconds: 60},
        tenant: ctx.tenant.id
      )
      |> Ash.create!(authorize?: false)

    user
    |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant.id)
    |> Ash.update!(authorize?: false)

    RP.update_reverse_site!(ctx.site_a, %{rate_limit_fields: true})
    :ok = ClientLimits.Plans.load(ClientLimits.Plans.table(), ctx.tenant.id)
    on_exit(fn -> :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_}, :_}) end)

    on_exit(fn ->
      :ets.match_delete(ClientLimits.Plans.table(), {{ctx.tenant.id, :_, :_}, :_})
    end)

    {user, key, {ctx.tenant.id, bucket, "client:" <> user.id}}
  end

  # Stops or resumes a peer's OS process through the shell's own `kill`:
  # the CI image has no `kill` binary.
  defp signal_peer!(os_pid, signal) do
    {_, 0} = System.cmd("sh", ["-c", "kill -#{signal} #{os_pid}"])
    :ok
  end

  # A `:peer` node in the pipeline store's ring running `ClientLimits.Rate`
  # (`Pipelines.ClientLimitsRingPeer`), this VM made a distributed node for
  # the test.
  defp start_rate_peer! do
    {_, 0} = System.cmd("epmd", ["-daemon"])

    unless Node.alive?() do
      name = :"reverse_h2_#{System.unique_integer([:positive])}@127.0.0.1"
      {:ok, _} = :net_kernel.start([name, :longnames])
      on_exit(fn -> :net_kernel.stop() end)
    end

    {:ok, peer, node} =
      :peer.start_link(%{
        name: :peer.random_name(),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      })

    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    Node.connect(node)
    :ok = :erpc.call(node, ClientLimitsRingPeer, :boot, [node()])

    assert_eventually(fn ->
      assert Enum.sort(Ring.members()) == Enum.sort([node(), node])
    end)

    node
  end

  defp mint_api_key!(user, tenant) do
    key =
      Alternera.Accounts.ClientApiKey
      |> Ash.Changeset.for_create(:create, %{
        client_id: user.id,
        tenant_id: tenant.id,
        name: "h2 key #{System.unique_integer([:positive])}"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    key.__metadata__.plaintext_key
  end

  # An HTTP/2-over-TLS upstream (a self-signed certificate) that tells the
  # test the `alternera-hops` values it got, as
  # `{:hops_upstream, protocol, values}`, and answers with them. Returns its
  # port.
  defp start_hops_h2_upstream! do
    parent = self()
    fixture = RP.generate_self_signed_cert("hops-upstream.test")
    dir = Path.join(System.tmp_dir!(), "alternera_hops_upstream_#{Ecto.UUID.generate()}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "cert.pem"), fixture.cert_pem)
    File.write!(Path.join(dir, "key.pem"), fixture.key_pem)

    respond = fn conn ->
      protocol = conn |> Plug.Conn.get_http_protocol() |> to_string()
      hops = for {"alternera-hops", value} <- conn.req_headers, do: value
      send(parent, {:hops_upstream, protocol, hops})
      send(parent, {:h2_upstream_headers, conn.req_headers})
      Plug.Conn.send_resp(conn, 200, Enum.join([protocol | hops], " "))
    end

    {:ok, bandit} =
      Bandit.start_link(
        plug: {Alternera.ResponderPlug, respond},
        scheme: :https,
        port: 0,
        ip: {127, 0, 0, 1},
        certfile: Path.join(dir, "cert.pem"),
        keyfile: Path.join(dir, "key.pem"),
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      try do
        Supervisor.stop(bandit, :normal, 1_000)
      catch
        :exit, _ -> :ok
      end

      File.rm_rf!(dir)
    end)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  # One GET to the HTTP/2 upstream's site carrying `hops`; `{status, body}`.
  defp hops_h2_get(ctx, path, hops, extra \\ []) do
    {sock, ps} = h2_connect(ctx.tls_port, ctx.h2_host)
    pair = H2HpackCodecPair.new(4096, 4096)

    pair =
      send_request(
        sock,
        pair,
        1,
        [
          {":method", "GET"},
          {":scheme", "https"},
          {":authority", ctx.h2_host},
          {":path", path},
          {"alternera-hops", hops}
        ] ++ extra
      )

    {status, body, _ps, _pair} = read_response(sock, ps, pair, 1)
    :ssl.close(sock)
    {status, body}
  end
end
