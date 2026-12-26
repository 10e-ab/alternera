defmodule Alternera.Integration.ReverseProxyWsTest do
  @moduledoc """
  T011 — Reverse-proxy WebSocket integration tests.

  Contract: `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`
    - WebSocket upgrades are relayed to the site's fixed upstream; frames flow
      in both directions (FR-005).
    - Recording: the session and its messages are recorded under the site's
      tenant (FR-024..026), via the existing WebSocket recorder.

  The upgrade goes through the reverse PLAIN-HTTP port (Host-routed), to a
  raw-TCP WebSocket echo upstream defined in this module (accepts the RFC 6455
  handshake, greets with a server-initiated frame, echoes client text frames).

  TDD (Phase 3.2): written BEFORE the reverse ingress exists. Fixture helpers
  live in `Alternera.ReverseProxyTestHelpers` (authored concurrently in
  test/support/). Runtime failures are the expected state until Phase 3.3.
  """

  # async: false — shared-mode sandbox so the relay/recorder processes can
  # reach Repo + TrafficRepo.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.TestHelpers

  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.Testing.TestMatcher
  alias Alternera.TrafficRepo

  @ws_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  # RFC 6455 §1.3 sample nonce.
  @ws_key "dGhlIHNhbXBsZSBub25jZQ=="

  setup do
    # reverse_proxy_enabled tenant (gating layer 3) via :update_reverse_proxy.
    tenant =
      RP.create_reverse_tenant!(%{name: "Reverse WS #{System.unique_integer([:positive])}"})

    upstream = start_ws_upstream()

    host = RP.unique_hostname("ws")

    # No server certificate — a plain-HTTP-only site (FR-016) is all the plain
    # listener needs.
    site =
      RP.create_reverse_site!(tenant,
        hostnames: [host],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: upstream.port
      )

    # Enables the installation flag + licensing feature and binds both ports.
    %{http_port: http_port} = RP.start_reverse_listeners!()

    on_exit(fn -> :gen_tcp.close(upstream.listener) end)

    %{
      tenant: tenant,
      site: site,
      host: host,
      http_port: http_port,
      upstream: upstream
    }
  end

  describe "trace headers" do
    # The WebSocket door's own copy (`reverse_put_traceparent/3`,
    # `reverse_put_request_start/3` in websocket_upgrade.ex).
    test "the upgrade request carries a traceparent and X-Request-Start when the site sends them",
         ctx do
      RP.update_reverse_site!(ctx.site, %{send_traceparent: true, send_request_start: true})

      head = ws_upgrade_head(ctx, [{"X-Request-Start", "t=1"}])

      assert [value] = head_values(head, "traceparent")
      assert ["00", trace, parent, "01"] = String.split(value, "-")
      assert parent == binary_part(trace, 16, 16)
      assert ["t=" <> micros] = head_values(head, "x-request-start")
      assert String.to_integer(micros) > 1
    end

    test "the upgrade request carries neither by default", ctx do
      head = ws_upgrade_head(ctx, [])

      assert head_values(head, "traceparent") == []
      assert head_values(head, "x-request-start") == []
    end
  end

  describe "the correlation header" do
    # The WebSocket door's own copy (`reverse_put_correlation_id/4` in
    # websocket_upgrade.ex), and its own recording of the handshake.
    setup ctx do
      RP.set_correlation_header!(ctx.tenant, "X-Correlation-ID")
      RP.update_reverse_site!(ctx.site, %{send_correlation_id: true})
      :ok
    end

    test "is added to the upgrade request with the exchange's id", ctx do
      head = ws_upgrade_head(ctx, [{"X_Correlation_Id", "abc"}])
      assert head_values(head, "x_correlation_id") == []
      row = RP.await_recorded_exchange(ctx.tenant.id, "/ws/fwd")

      assert head_values(head, "x-correlation-id") == [row.id]
      assert row.correlation_id == row.id
    end

    test "goes as the client sent it", ctx do
      head = ws_upgrade_head(ctx, [{"X-Correlation-Id", "abc"}])
      row = RP.await_recorded_exchange(ctx.tenant.id, "/ws/fwd")

      assert head_values(head, "x-correlation-id") == ["abc"]
      assert row.correlation_id == "abc"
    end
  end

  # F14: the WebSocket door's copy of the round count
  # (`reverse_upgrade_headers_block/2` in websocket_upgrade.ex).
  describe "the round count (Alternera-Hops)" do
    test "the upgrade request goes upstream with the count it came with plus one", ctx do
      head = ws_upgrade_head(ctx, [{"Alternera-Hops", "4"}, {"alternera-hops", "x"}])

      assert head_values(head, "alternera-hops") == ["5"]
    end

    test "an upgrade that has been round the proxy 8 times is 508, never dialed", ctx do
      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

      upgrade =
        "GET /ws/loop HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n" <>
          "Alternera-Hops: 8\r\n\r\n"

      :ok = :gen_tcp.send(sock, upgrade)
      {:ok, head} = read_until_double_crlf(sock, 5_000)
      :gen_tcp.close(sock)

      assert head =~ "HTTP/1.1 508"
      refute_receive {:upstream_ws_head, _head}, 200
      assert :counters.get(ctx.upstream.hits, 1) == 0

      assert_eventually(fn ->
        assert [[508, "proxy_refused", "loop_detected"]] =
                 ws_query(
                   "SELECT status_code, termination, termination_reason " <>
                     "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE '%/ws/loop'",
                   [Ecto.UUID.dump!(ctx.tenant.id)]
                 )
      end)
    end
  end

  describe "forwarded headers (forward_headers: true)" do
    # The WebSocket door carries its own verbatim copy of the forwarded-header
    # functions (websocket_upgrade.ex), separate from H1PoolForwarder's. These
    # pin the WS copy against the same contract the H1 door's tests pin: the
    # address the proxy saw replaces the client's chain (REV-6 of
    # docs/PROXY_SECURITY_REVIEW.md; the chain used to be appended to).
    test "a client's X-Forwarded-For chain is replaced by the address the proxy saw", ctx do
      head =
        ws_upgrade_head(ctx, [
          {"X-Forwarded-For", "203.0.113.7"},
          {"x-forwarded-for", "203.0.113.8"}
        ])

      assert head_values(head, "x-forwarded-for") == ["127.0.0.1"],
             "WS door must replace the forwarded chain. Head:\n#{head}"
    end

    test "a client's Forwarded and X-Real-IP never reach the upstream", ctx do
      head =
        ws_upgrade_head(ctx, [
          {"Forwarded", "for=203.0.113.7;proto=https"},
          {"X-Real-IP", "203.0.113.7"}
        ])

      assert head_values(head, "forwarded") == []
      assert head_values(head, "x-real-ip") == []
      assert head_values(head, "x-forwarded-for") == ["127.0.0.1"]
    end

    test "a client's duplicate X-Forwarded-Proto lines are replaced by one", ctx do
      head =
        ws_upgrade_head(ctx, [
          {"X-Forwarded-Proto", "https"},
          {"X-Forwarded-Host", "first.example"},
          {"X-Forwarded-Proto", "https"}
        ])

      assert head_values(head, "x-forwarded-proto") == ["http"]
      assert head_values(head, "x-forwarded-host") == [ctx.host]
    end

    # An upstream that maps headers to CGI variables reads `X_Forwarded_For`
    # as `X-Forwarded-For`: the twins leave with the client's own copies.
    test "the `_` and `.` twins of the forwarded headers never reach the upstream", ctx do
      head =
        ws_upgrade_head(ctx, [
          {"X_Forwarded_For", "10.0.0.1"},
          {"X.Forwarded.Proto", "https"},
          {"X_Real_IP", "10.0.0.1"},
          {"X_Kept", "1"}
        ])

      assert head_values(head, "x_forwarded_for") == []
      assert head_values(head, "x.forwarded.proto") == []
      assert head_values(head, "x_real_ip") == []
      assert head_values(head, "x_kept") == ["1"]
    end

    test "the client's other forwarding headers and a header's twin never reach the upstream",
         ctx do
      head =
        ws_upgrade_head(ctx, [
          {"X-Forwarded-Prefix", "//evil.example"},
          {"X-Original-URL", "/admin"},
          {"X-Tenant", "a"},
          {"X_Tenant", "b"}
        ])

      assert head_values(head, "x-forwarded-prefix") == []
      assert head_values(head, "x-original-url") == []
      assert head_values(head, "x-tenant") == ["a"]
      assert head_values(head, "x_tenant") == []
      assert head_values(head, "x-forwarded-for") == ["127.0.0.1"]
    end

    test "injects the forwarded trio when the client sent none", ctx do
      head = ws_upgrade_head(ctx, [])

      assert raw_head_value(head, "x-forwarded-for") == "127.0.0.1"
      assert raw_head_value(head, "x-forwarded-proto") == "http"
      assert raw_head_value(head, "x-forwarded-host") == ctx.host
    end
  end

  describe "the site's own upstream" do
    # The upgrade dials through `WebSocketUpgrade`, which has its own copy of
    # the guard call: a loopback upstream is for the allowlist to admit there
    # too.
    test "on loopback is not dialed without the SSRF allowlist", ctx do
      Alternera.SecureIngressTestHelpers.without_ssrf_allowlist(fn ->
        {:ok, sock} =
          :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

        upgrade =
          "GET /ws/guarded HTTP/1.1\r\n" <>
            "Host: #{ctx.host}\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
            "Sec-WebSocket-Version: 13\r\n\r\n"

        :ok = :gen_tcp.send(sock, upgrade)
        {:ok, head} = read_until_double_crlf(sock, 5_000)
        :gen_tcp.close(sock)

        assert head =~ "HTTP/1.1 502"
      end)

      assert :counters.get(ctx.upstream.hits, 1) == 0

      # The refused upgrade is recorded as a refused address, which the
      # monitor's note keys on; its URL names the upstream it would dial.
      assert_eventually(fn ->
        assert [[502, "proxy_refused", "refused_address", url]] =
                 ws_query(
                   "SELECT status_code, termination, termination_reason, url " <>
                     "FROM http_exchanges WHERE tenant_id = $1 AND url LIKE '%/ws/guarded'",
                   [Ecto.UUID.dump!(ctx.tenant.id)]
                 )

        assert URI.parse(url).host == "127.0.0.1"
      end)
    end
  end

  # Finding REV-8 of `docs/PROXY_SECURITY_REVIEW.md`: a relayed WebSocket asks
  # nothing of the vhost table after its handshake, so nothing ended it when
  # its site was disabled.
  describe "a site that is disabled" do
    test "has its established WebSocket closed", ctx do
      # The tracker tables belong to the forward listener's init; production
      # runs both listeners.
      Alternera.SecureIngressTestHelpers.start_forward_proxy!()

      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

      upgrade =
        "GET /ws/live HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n\r\n"

      :ok = :gen_tcp.send(sock, upgrade)
      {:ok, head, _buf} = read_head_keep_rest(sock, 5_000)
      assert head =~ "HTTP/1.1 101"

      RP.set_reverse_site_enabled!(ctx.site, false)

      assert closed_within?(sock, 8_000)
    end
  end

  # A request signs in each time; a WebSocket signs in once, at its handshake.
  # Removing the key or switching the client off refused the next handshake
  # and left the open session relaying.
  describe "a client that signed in to a WebSocket" do
    setup ctx do
      Alternera.SecureIngressTestHelpers.start_forward_proxy!()

      site = RP.update_reverse_site!(ctx.site, %{sign_in: :required})

      client =
        create_client(ctx.tenant, %{auth_methods: [:api_key], reverse_site_ids: [site.id]})

      %{site: site, client: client}
    end

    defp mint_key_record!(client, tenant) do
      record =
        Alternera.Accounts.ClientApiKey
        |> Ash.Changeset.for_create(:create, %{
          client_id: client.id,
          tenant_id: tenant.id,
          name: "test key"
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {record.__metadata__.plaintext_key, record}
    end

    defp signed_in_session(ctx, key) do
      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

      upgrade =
        "GET /ws/live HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Authorization: Bearer #{key}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n\r\n"

      :ok = :gen_tcp.send(sock, upgrade)
      {:ok, head, _buf} = read_head_keep_rest(sock, 5_000)
      assert head =~ "HTTP/1.1 101"
      sock
    end

    test "has the session closed when its key is removed", ctx do
      {key, record} = mint_key_record!(ctx.client, ctx.tenant)
      sock = signed_in_session(ctx, key)

      Ash.destroy!(record, authorize?: false)

      assert closed_within?(sock, 8_000)
    end

    test "has the session closed when the client is switched off", ctx do
      {key, _record} = mint_key_record!(ctx.client, ctx.tenant)
      sock = signed_in_session(ctx, key)

      Ash.update!(ctx.client, %{active: false}, authorize?: false)

      assert closed_within?(sock, 8_000)
    end

    test "keeps the session when the client gets another key", ctx do
      {key, _record} = mint_key_record!(ctx.client, ctx.tenant)
      sock = signed_in_session(ctx, key)

      mint_key_record!(ctx.client, ctx.tenant)

      refute closed_within?(sock, 1_000)
    end
  end

  describe "WebSocket upgrade through the reverse listener" do
    test "upgrade is relayed, frames flow both ways, session + messages recorded", ctx do
      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

      upgrade =
        "GET /ws/chat HTTP/1.1\r\n" <>
          "Host: #{ctx.host}\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
          "Sec-WebSocket-Version: 13\r\n\r\n"

      :ok = :gen_tcp.send(sock, upgrade)

      # The relayed 101 head and the upstream's greeting frame may share a TCP
      # segment — keep any leftover bytes past the header terminator.
      {:ok, head, buf} = read_head_keep_rest(sock, 5_000)

      assert head =~ "HTTP/1.1 101",
             "expected 101 Switching Protocols relayed from the upstream, got: #{inspect(head)}"

      expected_accept = Base.encode64(:crypto.hash(:sha, @ws_key <> @ws_guid))

      assert head =~ expected_accept,
             "the upstream's Sec-WebSocket-Accept must be relayed verbatim"

      assert :counters.get(ctx.upstream.hits, 1) == 1,
             "the upgrade must reach the site's fixed upstream"

      # Server → client: the upstream greets right after the handshake.
      greeting = <<0x81, 12, "server-hello">>
      {received, buf} = recv_buffered(sock, buf, byte_size(greeting), 5_000)
      assert received == greeting

      # Client → server: masked text frame (clients MUST mask, RFC 6455 §5.1).
      mask = <<0xDE, 0xAD, 0xBE, 0xEF>>
      :ok = :gen_tcp.send(sock, <<0x81, 0x86>> <> mask <> mask_payload("ping-1", mask))

      # Server → client: the upstream echoes with an unmasked text frame.
      echoed = <<0x81, 11, "echo:ping-1">>
      {received, buf} = recv_buffered(sock, buf, byte_size(echoed), 5_000)
      assert received == echoed

      # Close handshake: masked client close, upstream close reply relayed back.
      :ok = :gen_tcp.send(sock, <<0x88, 0x80>> <> mask)
      {received, _buf} = recv_buffered(sock, buf, 2, 5_000)
      assert received == <<0x88, 0x00>>

      :gen_tcp.close(sock)

      # ── Recording: session under the tenant, pointing at the site upstream ──
      session_id =
        assert_eventually(
          fn ->
            rows =
              ws_query(
                "SELECT id, upstream_host, upstream_port FROM websocket_sessions WHERE tenant_id = $1",
                [Ecto.UUID.dump!(ctx.tenant.id)]
              )

            assert [[session_id, upstream_host, upstream_port] | _] = rows,
                   "expected a websocket_sessions row recorded under the tenant"

            assert upstream_host == "127.0.0.1"
            assert upstream_port == ctx.upstream.port
            session_id
          end,
          timeout: 10_000
        )

      # ── Recording: messages for both directions ──
      assert_eventually(
        fn ->
          rows =
            ws_query(
              "SELECT direction, payload_text, payload_preview FROM websocket_messages " <>
                "WHERE tenant_id = $1 AND session_id = $2",
              [Ecto.UUID.dump!(ctx.tenant.id), session_id]
            )

          messages =
            Enum.map(rows, fn [direction, payload_text, payload_preview] ->
              {direction, payload_text || payload_preview || ""}
            end)

          assert Enum.any?(messages, fn {_d, payload} -> payload =~ "ping-1" end),
                 "expected the client->server frame to be recorded, got: #{inspect(messages)}"

          assert Enum.any?(messages, fn {_d, payload} ->
                   payload =~ "server-hello" or payload =~ "echo:ping-1"
                 end),
                 "expected a server->client frame to be recorded, got: #{inspect(messages)}"

          directions = messages |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

          assert length(directions) >= 2,
                 "expected messages recorded in BOTH directions, got: #{inspect(messages)}"
        end,
        timeout: 10_000
      )
    end
  end

  # The whole door in front of the upgrade: the lists apply to what is
  # stored, never to what the upstream gets.
  describe "the handshake's credentials under the tenant's redaction" do
    setup ctx do
      tenant =
        Alternera.SecureIngressTestHelpers.set_tenant!(ctx.tenant, %{
          redaction_enabled: true,
          redact_headers: ["authorization", "x-api-key"],
          redact_query_params: ["token"]
        })

      %{tenant: tenant}
    end

    test "are not stored for a handshake through the reverse door", ctx do
      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

      assert_handshake_stored_redacted(ctx, sock, "/ws/redacted", ctx.host, "")
    end

    test "are not stored for a handshake through the forward door", ctx do
      %{port: port} = Alternera.SecureIngressTestHelpers.start_forward_proxy!()
      client = create_client(ctx.tenant)
      auth = Base.encode64("#{client.username}:#{client.__metadata__[:plaintext_password]}")

      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
      origin = "127.0.0.1:#{ctx.upstream.port}"

      assert_handshake_stored_redacted(
        ctx,
        sock,
        "http://#{origin}/ws/redacted",
        origin,
        "Proxy-Authorization: Basic #{auth}\r\n"
      )
    end

    defp assert_handshake_stored_redacted(ctx, sock, target, host, extra) do
      spy = create_handshake_spy(ctx.tenant)

      :ok =
        :gen_tcp.send(
          sock,
          "GET #{target}?token=query-secret&room=1 HTTP/1.1\r\n" <>
            "Host: #{host}\r\n" <>
            extra <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Authorization: Bearer header-secret\r\n" <>
            "X-Api-Key: header-secret\r\n" <>
            "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )

      {:ok, answer, _buf} = read_head_keep_rest(sock, 5_000)
      assert answer =~ "HTTP/1.1 101"

      assert_receive {:upstream_ws_head, head}, 5_000
      assert head_values(head, "authorization") == ["Bearer header-secret"]
      assert head =~ "token=query-secret"
      :gen_tcp.close(sock)

      redacted = Alternera.DataRedactor.redacted_value()
      tenant_id = [Ecto.UUID.dump!(ctx.tenant.id)]

      assert_eventually(fn ->
        assert [[headers, query]] =
                 ws_query(
                   "SELECT request_headers, query_params FROM http_exchanges " <>
                     "WHERE tenant_id = $1 AND status_code = 101",
                   tenant_id
                 )

        assert headers["authorization"] == redacted
        assert headers["x-api-key"] == redacted
        assert query == %{"token" => redacted, "room" => "1"}

        assert [[^query]] =
                 ws_query(
                   "SELECT query_params FROM websocket_sessions WHERE tenant_id = $1",
                   tenant_id
                 )

        # A spy that matched the handshake keeps a record of its own.
        assert [["success", snapshot, results]] =
                 ws_query(
                   "SELECT execution_result, request_snapshot, assertion_results " <>
                     "FROM test_executions WHERE test_id = $1",
                   [Ecto.UUID.dump!(spy.id)]
                 )

        assert snapshot["query_string"] == "token=#{redacted}&room=1"
        refute inspect([snapshot, results], limit: :infinity) =~ "-secret"
      end)
    end

    defp create_handshake_spy(tenant) do
      spy =
        Alternera.Testing.Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "spy on the handshake",
          type: :spy,
          enabled: true,
          priority: 100,
          status_code: 200,
          conditions: %{
            "1" => %{
              "type" => "path",
              "pattern" => "/ws/redacted",
              "operator" => "equals",
              "enabled" => true
            }
          },
          assertions: %{
            "combinator" => "and",
            "groups" => [],
            "assertions" => [
              %{
                "id" => "token",
                "type" => "request_query",
                "param_name" => "token",
                "operator" => "equals",
                "value" => "query-secret"
              }
            ]
          }
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
      on_exit(fn -> TestMatcher.invalidate_for_tenant(tenant.id) end)
      spy
    end
  end

  # ── recording query helper ───────────────────────────────────────────────

  # Drives an upgrade through the reverse listener and returns the head the
  # UPSTREAM received — which is where forwarded-header injection is visible.
  # Reads past whatever frames arrive; true once the peer has closed.
  defp closed_within?(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, _frames} -> closed_within?(sock, timeout)
      {:error, :closed} -> true
      {:error, :timeout} -> false
    end
  end

  defp ws_upgrade_head(ctx, extra_headers) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, ctx.http_port, [:binary, active: false], 5_000)

    extra = Enum.map_join(extra_headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)

    upgrade =
      "GET /ws/fwd HTTP/1.1\r\n" <>
        "Host: #{ctx.host}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{@ws_key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n" <> extra <> "\r\n"

    :ok = :gen_tcp.send(sock, upgrade)

    assert_receive {:upstream_ws_head, head}, 10_000

    :gen_tcp.close(sock)
    head
  end

  # Value of a header in a RAW request head (the upstream's bytes), by
  # lowercased name. The suites' other helpers take decoded header lists.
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

  # Every value of a header in a raw head, in order.
  defp head_values(head, lname) do
    for line <- String.split(head, "\r\n"),
        [k, v] <- [String.split(line, ":", parts: 2)],
        String.downcase(String.trim(k)) == lname,
        do: String.trim(v)
  end

  defp ws_query(sql, params) do
    case TrafficRepo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        rows

      {:error, _} ->
        # Treat query errors as "no rows yet" so assert_eventually reports a
        # clean assertion failure.
        []
    end
  end

  # ── raw-TCP WebSocket echo upstream ──────────────────────────────────────
  #
  # Accepts the RFC 6455 handshake, immediately sends a "server-hello" text
  # frame, echoes client text frames as "echo:<payload>", and answers the
  # close handshake. Also counts accepted connections (upgrade spy).

  defp start_ws_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])
    # The handshake head is reported to the test so forwarded-header
    # injection can be asserted on the bytes the upstream actually saw.
    parent = self()

    spawn(fn -> ws_accept_loop(listener, hits, parent) end)

    %{listener: listener, port: port, hits: hits}
  end

  defp ws_accept_loop(listener, hits, parent) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> ws_handle(s, parent)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        ws_accept_loop(listener, hits, parent)

      {:error, _} ->
        :ok
    end
  end

  defp ws_handle(sock, parent) do
    with {:ok, head} <- read_until_double_crlf(sock, 10_000),
         _ = send(parent, {:upstream_ws_head, head}),
         {:ok, key} <- ws_key_of(head) do
      accept = Base.encode64(:crypto.hash(:sha, key <> @ws_guid))

      response =
        "HTTP/1.1 101 Switching Protocols\r\n" <>
          "Upgrade: websocket\r\n" <>
          "Connection: Upgrade\r\n" <>
          "Sec-WebSocket-Accept: #{accept}\r\n\r\n"

      :ok = :gen_tcp.send(sock, response)

      # Server-initiated greeting frame (server frames are unmasked).
      :ok = :gen_tcp.send(sock, <<0x81, 12, "server-hello">>)

      ws_echo_loop(sock)
    else
      _ -> :gen_tcp.close(sock)
    end
  end

  defp ws_key_of(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value({:error, :no_key}, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "sec-websocket-key" do
            {:ok, String.trim(v)}
          end

        _ ->
          nil
      end
    end)
  end

  # Minimal frame loop: handles masked client frames with payload < 126 bytes
  # (all this test sends). Text → echo back "echo:<payload>". Close → reply
  # close and shut down.
  defp ws_echo_loop(sock) do
    with {:ok, <<fin_op, mask_len>>} <- recv_exact(sock, 2, 30_000),
         opcode = Bitwise.band(fin_op, 0x0F),
         len = Bitwise.band(mask_len, 0x7F),
         true <- Bitwise.band(mask_len, 0x80) == 0x80 or {:error, :unmasked_client_frame},
         {:ok, mask} <- recv_exact(sock, 4, 30_000),
         {:ok, masked_payload} <- recv_exact(sock, len, 30_000) do
      payload = mask_payload(masked_payload, mask)

      case opcode do
        # Text: echo.
        0x1 ->
          resp = "echo:" <> payload
          :ok = :gen_tcp.send(sock, <<0x81, byte_size(resp)>> <> resp)
          ws_echo_loop(sock)

        # Close: reply close, done.
        0x8 ->
          _ = :gen_tcp.send(sock, <<0x88, 0x00>>)
          :gen_tcp.close(sock)

        _ ->
          ws_echo_loop(sock)
      end
    else
      _ -> :gen_tcp.close(sock)
    end
  end

  defp recv_exact(_sock, 0, _timeout), do: {:ok, <<>>}

  defp recv_exact(sock, n, timeout), do: :gen_tcp.recv(sock, n, timeout)

  defp mask_payload(payload, mask) do
    payload
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, i} -> Bitwise.bxor(byte, :binary.at(mask, rem(i, 4))) end)
    |> :binary.list_to_bin()
  end

  defp read_until_double_crlf(sock, timeout), do: do_read_head(sock, <<>>, timeout)

  defp do_read_head(sock, acc, timeout) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, timeout) do
        {:ok, bytes} -> do_read_head(sock, acc <> bytes, timeout)
        err -> err
      end
    end
  end

  # Like read_until_double_crlf/2 but splits off (and returns) any bytes that
  # arrived after the header terminator.
  defp read_head_keep_rest(sock, timeout), do: do_read_head_keep_rest(sock, <<>>, timeout)

  defp do_read_head_keep_rest(sock, acc, timeout) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx + 4)
        rest = binary_part(acc, idx + 4, byte_size(acc) - idx - 4)
        {:ok, head, rest}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout) do
          {:ok, bytes} -> do_read_head_keep_rest(sock, acc <> bytes, timeout)
          err -> err
        end
    end
  end

  # Buffered exact-size read: consume from `buf` first, then the socket.
  defp recv_buffered(sock, buf, n, timeout) do
    if byte_size(buf) >= n do
      <<wanted::binary-size(^n), rest::binary>> = buf
      {wanted, rest}
    else
      case :gen_tcp.recv(sock, 0, timeout) do
        {:ok, bytes} ->
          recv_buffered(sock, buf <> bytes, n, timeout)

        err ->
          flunk("expected #{n} more bytes from the relay, got: #{inspect(err)}")
      end
    end
  end
end
