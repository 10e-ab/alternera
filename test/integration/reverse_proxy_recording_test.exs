defmodule Alternera.Integration.ReverseProxyRecordingTest do
  @moduledoc """
  T012 — Reverse-proxy recording & tenant policy application integration tests.

  Contracts:
    - `specs/026-reverse-proxy-support/contracts/ingress_behavior.md` §Recording:
      every proxied request → `http_exchange` with `direction: "reverse"`,
      `reverse_site_id`, tenant policies applied; one `inbound_connection` row
      per client connection (keep-alive reuse) with `sni_hostname`/`local_port`;
      mock-rule hits never contact the upstream; rate-limit-exceeded traffic is
      proxied but not recorded.
    - `specs/026-reverse-proxy-support/data-model.md` §5: HttpExchange gains
      `direction` (enum, default :forward) + nullable `reverse_site_id`.

  TDD (Phase 3.2): written BEFORE the reverse ingress exists. Fixture helpers
  live in `Alternera.ReverseProxyTestHelpers` (authored concurrently in
  test/support/). Runtime failures are the expected state until Phase 3.3;
  a not-yet-migrated `direction` column also lands here as a clean assertion
  timeout (query errors are treated as "no rows yet").
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use Alternera.DataCase, async: false

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import Alternera.TestHelpers

  alias Alternera.Proxy.SiteCache
  alias Alternera.RateLimiting.RateLimitChecker
  alias Alternera.ReverseProxyTestHelpers, as: RP
  alias Alternera.Testing.Test, as: MockTest
  alias Alternera.Testing.TestMatcher
  alias Alternera.TrafficRepo

  setup do
    # reverse_proxy_enabled tenant (gating layer 3) via :update_reverse_proxy.
    tenant =
      RP.create_reverse_tenant!(%{
        name: "Reverse Recording #{System.unique_integer([:positive])}"
      })

    upstream = start_h1_upstream("reverse-upstream-body")

    host = RP.unique_hostname("rec")

    {cert, _fixture} = RP.create_server_certificate!(tenant, hostname: host)

    site =
      RP.create_reverse_site!(tenant,
        hostnames: [host],
        upstream_scheme: :http,
        upstream_host: "127.0.0.1",
        upstream_port: upstream.port,
        server_certificate_id: cert.id
      )

    # Enables the installation flag + licensing feature and binds both ports.
    %{http_port: http_port, tls_port: tls_port} = RP.start_reverse_listeners!()

    on_exit(fn -> :gen_tcp.close(upstream.listener) end)

    %{
      tenant: tenant,
      site: site,
      host: host,
      http_port: http_port,
      tls_port: tls_port,
      upstream: upstream
    }
  end

  describe "direction + reverse_site_id + tenant attribution (FR-024)" do
    test "a proxied request records an exchange with direction :reverse and the site id", ctx do
      response =
        plain_request(
          ctx.http_port,
          "GET /rev-dir HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert response =~ "HTTP/1.1 200"
      assert response =~ "reverse-upstream-body"

      assert_eventually(
        fn ->
          rows =
            exchange_rows(ctx.tenant.id, "/rev-dir", "direction, reverse_site_id, tenant_id")

          assert [[direction, reverse_site_id, tenant_id] | _] = rows,
                 "expected a recorded http_exchange for /rev-dir"

          assert to_string(direction) == "reverse",
                 "exchange direction must be :reverse (data-model.md §5), got: #{inspect(direction)}"

          assert reverse_site_id != nil, "reverse_site_id must be set"
          assert Ecto.UUID.load!(reverse_site_id) == ctx.site.id
          assert Ecto.UUID.load!(tenant_id) == ctx.tenant.id
        end,
        timeout: 10_000
      )
    end
  end

  describe "a site that sends a traceparent" do
    # The header the upstream logs must lead back to the recorded row: an
    # exchange that started its trace is its own trace, so the trace-id is
    # the row's id and `trace_id` stays NULL.
    test "names the recorded exchange as trace and parent", ctx do
      upstream = RP.start_upstream!()
      host = RP.unique_hostname("rec-trace")

      ctx.tenant
      |> RP.create_reverse_site!(hostname: host, upstream_port: upstream.port)
      |> RP.update_reverse_site!(%{send_traceparent: true})

      response =
        plain_request(
          ctx.http_port,
          "GET /rev-trace HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
        )

      assert response =~ "HTTP/1.1 200"

      assert [raw] = RP.upstream_requests(upstream)
      {_line, headers} = RP.parse_h1_head(raw)

      assert ["00", trace, parent, "01"] =
               headers |> RP.header_value("traceparent") |> String.split("-")

      assert parent == binary_part(trace, 16, 16)

      assert_eventually(
        fn ->
          assert [[id, nil]] = exchange_rows(ctx.tenant.id, "/rev-trace", "id, trace_id")
          assert id |> Ecto.UUID.load!() |> String.replace("-", "") == trace
        end,
        timeout: 10_000
      )
    end
  end

  describe "a site upstream the SSRF guard refuses" do
    # The H1 row's URL is the site's hostname, not the upstream: the
    # monitor's note finds the host through `reverse_site_id`.
    test "records a refused address against the site", ctx do
      Alternera.SecureIngressTestHelpers.without_ssrf_allowlist(fn ->
        response =
          plain_request(
            ctx.http_port,
            "GET /rev-refused HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
          )

        assert response =~ "HTTP/1.1 502"
        assert response =~ "request blocked by SSRF protection"
      end)

      assert_eventually(
        fn ->
          assert [[502, "proxy_refused", "refused_address", "not_called", site_id]] =
                   exchange_rows(
                     ctx.tenant.id,
                     "/rev-refused",
                     "status_code, termination, termination_reason, upstream, reverse_site_id"
                   )

          assert Ecto.UUID.load!(site_id) == ctx.site.id
        end,
        timeout: 10_000
      )
    end
  end

  describe "inbound connection recording (FR-026)" do
    test "TLS keep-alive: one inbound_connection with sni/local_port reused across two exchanges",
         ctx do
      {:ok, %{transport: :ssl, socket: sock}} =
        RP.open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["http/1.1"])

      :ok =
        :ssl.send(
          sock,
          "GET /ka-1 HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: keep-alive\r\n\r\n"
        )

      resp1 = ssl_recv_response(sock)
      assert resp1 =~ "HTTP/1.1 200"

      :ok =
        :ssl.send(
          sock,
          "GET /ka-2 HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      resp2 = ssl_recv_response(sock)
      assert resp2 =~ "HTTP/1.1 200"

      :ssl.close(sock)

      inbound_id =
        assert_eventually(
          fn ->
            rows_1 = exchange_rows(ctx.tenant.id, "/ka-1", "inbound_connection_id")
            rows_2 = exchange_rows(ctx.tenant.id, "/ka-2", "inbound_connection_id")

            assert [[id_1] | _] = rows_1, "expected an exchange for /ka-1"
            assert [[id_2] | _] = rows_2, "expected an exchange for /ka-2"

            assert id_1 != nil, "exchanges must carry inbound_connection_id"

            assert id_1 == id_2,
                   "both keep-alive requests must reuse ONE inbound_connection row"

            id_1
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          rows =
            traffic_query(
              "SELECT sni_hostname, local_port, tls_version, key_exchange, " <>
                "client_offered_post_quantum FROM inbound_connections WHERE id = $1",
              [inbound_id]
            )

          assert [[sni_hostname, local_port, tls_version, key_exchange, offered_pq]] = rows,
                 "expected the inbound_connections row referenced by the exchanges"

          assert sni_hostname == ctx.host,
                 "inbound connection must record the SNI hostname"

          assert local_port == ctx.tls_port,
                 "inbound connection local_port must be the reverse TLS port"

          # The client is this runtime with its defaults: TLS 1.3, the
          # post-quantum hybrid offered first and chosen.
          assert tls_version == "TLS 1.3"
          assert key_exchange == "X25519MLKEM768"
          assert offered_pq == true
        end,
        timeout: 10_000
      )
    end

    test "a classical-only client is recorded with its classical group and offer", ctx do
      {:ok, %{transport: :ssl, socket: sock}} =
        RP.open_tls_client(ctx.tls_port,
          sni: ctx.host,
          alpn: ["http/1.1"],
          ssl: [supported_groups: [:x25519]]
        )

      :ok =
        :ssl.send(
          sock,
          "GET /classical HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert ssl_recv_response(sock) =~ "HTTP/1.1 200"
      :ssl.close(sock)

      inbound_id =
        assert_eventually(
          fn ->
            assert [[id] | _] =
                     exchange_rows(ctx.tenant.id, "/classical", "inbound_connection_id")

            assert id != nil
            id
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          assert [["x25519", false]] =
                   traffic_query(
                     "SELECT key_exchange, client_offered_post_quantum " <>
                       "FROM inbound_connections WHERE id = $1",
                     [inbound_id]
                   )
        end,
        timeout: 10_000
      )
    end
  end

  describe "a site's own client key exchange setting" do
    defp set_site_key_exchange(ctx, setting, report_only) do
      {:ok, _} =
        ctx.site
        |> Ash.Changeset.for_update(:update, %{
          key_exchange_client: setting,
          key_exchange_client_report_only: report_only
        })
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      :ok = SiteCache.refresh()
    end

    defp classical_client(ctx),
      do:
        RP.open_tls_client(ctx.tls_port,
          sni: ctx.host,
          alpn: ["http/1.1"],
          ssl: [supported_groups: [:x25519]]
        )

    test "Require in report-only lets a classical client through and marks it", ctx do
      # The tenant prefers; the site's own setting is what marks the row.
      set_site_key_exchange(ctx, :require, true)

      {:ok, %{transport: :ssl, socket: sock}} = classical_client(ctx)

      :ok =
        :ssl.send(
          sock,
          "GET /site-report HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert ssl_recv_response(sock) =~ "HTTP/1.1 200"
      :ssl.close(sock)

      inbound_id =
        assert_eventually(
          fn ->
            assert [[id] | _] =
                     exchange_rows(ctx.tenant.id, "/site-report", "inbound_connection_id")

            assert id != nil
            id
          end,
          timeout: 10_000
        )

      assert_eventually(
        fn ->
          assert [[true]] =
                   traffic_query(
                     "SELECT key_exchange_would_refuse FROM inbound_connections WHERE id = $1",
                     [inbound_id]
                   )
        end,
        timeout: 10_000
      )
    end

    @tag capture_log: true
    test "Require enforced refuses a classical client in the handshake", ctx do
      set_site_key_exchange(ctx, :require, false)

      assert {:error, _reason} = classical_client(ctx)

      # A client that offers the hybrid still gets through.
      {:ok, %{transport: :ssl, socket: sock}} =
        RP.open_tls_client(ctx.tls_port, sni: ctx.host, alpn: ["http/1.1"])

      :ok =
        :ssl.send(sock, "GET /site-pq HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n")

      assert ssl_recv_response(sock) =~ "HTTP/1.1 200"
      :ssl.close(sock)
    end
  end

  describe "tenant masking/redaction policy applied to recorded bodies (FR-019)" do
    test "a configured body pattern is redacted in the stored request body", ctx do
      update_tenant_and_sync(ctx.tenant, %{
        redaction_enabled: true,
        redact_body_patterns: ["secret-token-[0-9]+"]
      })

      body = "user=alice&password=secret-token-12345"

      response =
        plain_request(
          ctx.http_port,
          "POST /masked HTTP/1.1\r\n" <>
            "Host: #{ctx.host}\r\n" <>
            "Content-Type: application/x-www-form-urlencoded\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body
        )

      assert response =~ "HTTP/1.1 200"

      assert_eventually(
        fn ->
          rows = exchange_rows(ctx.tenant.id, "/masked", "request_text_body")

          assert [[stored_body] | _] = rows, "expected a recorded exchange for /masked"
          assert stored_body != nil, "request body must be stored"

          refute stored_body =~ "secret-token-12345",
                 "the sensitive value must NOT be stored in clear text"

          assert stored_body =~ "[REDACTED]",
                 "the tenant's body pattern must be applied to the stored body"
        end,
        timeout: 10_000
      )
    end
  end

  describe "test-control headers from a reverse client" do
    # A client of a reverse site is anyone who can reach it. The headers that
    # create, update and delete tests are an instrumented client's tools on
    # the forward door, where the client is one of the tenant's clients.
    defp tests_of(tenant), do: Ash.read!(MockTest, authorize?: false, tenant: tenant.id)

    defp control_request(ctx, path, control_header) do
      plain_request(
        ctx.http_port,
        "GET #{path} HTTP/1.1\r\nHost: #{ctx.host}\r\nALTERNERA-TEST-ID: rev-client\r\n" <>
          "#{control_header}\r\nConnection: close\r\n\r\n"
      )
    end

    # The header would have acted when the exchange ended, which the complete
    # response on a closed connection says it has; the test it would have
    # written follows within moments. Not tied to the recorded row, which a
    # busy machine can delay past any timeout worth waiting for.
    defp settle, do: Process.sleep(1_500)

    test "a CREATE header is forwarded like any header and creates no test", ctx do
      response = control_request(ctx, "/ctl-create", "ALTERNERA-TEST-CREATE: true")

      assert response =~ "HTTP/1.1 200"
      assert response =~ "reverse-upstream-body"

      settle()
      assert tests_of(ctx.tenant) == []
    end

    test "a DELETE header deletes nothing", ctx do
      {:ok, existing} =
        MockTest
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "kept",
          type: :mock,
          enabled: false,
          conditions: %{
            "1" => %{
              "type" => "header",
              "field" => "ALTERNERA-TEST-ID",
              "value" => "rev-client",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      response = control_request(ctx, "/ctl-delete", "ALTERNERA-TEST-DELETE: true")
      assert response =~ "HTTP/1.1 200"

      settle()
      assert [%{id: id}] = tests_of(ctx.tenant)
      assert id == existing.id
    end
  end

  describe "mock rules on the reverse path (scenario 9)" do
    test "a mock matching the site's host is served without contacting the upstream, and the execution is recorded",
         ctx do
      mock_body = ~s({"mocked":"reverse"})

      {:ok, mock} =
        MockTest
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "reverse mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 100,
          host_pattern: ctx.host,
          conditions: %{
            "2" => %{
              "type" => "path",
              "pattern" => "/mocked",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"}
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)

      hits_before = :counters.get(ctx.upstream.hits, 1)

      response =
        plain_request(
          ctx.http_port,
          "GET /mocked HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      assert response =~ "HTTP/1.1 200"
      assert response =~ mock_body, "the mock response must be served, got: #{inspect(response)}"

      assert :counters.get(ctx.upstream.hits, 1) == hits_before,
             "a mock hit must NEVER contact the site's upstream"

      # The mock-served exchange records the execution under the tenant.
      assert_eventually(
        fn ->
          rows =
            exchange_rows(
              ctx.tenant.id,
              "/mocked",
              "direction, executed_test_id IS NOT NULL, executed_test_id"
            )

          assert [[direction, test_executed, executed_test_id] | _] = rows,
                 "expected the mock-served exchange to be recorded"

          assert to_string(direction) == "reverse"
          assert test_executed == true, "the exchange must record that a mock executed"
          assert executed_test_id != nil
          assert Ecto.UUID.load!(executed_test_id) == mock.id
        end,
        timeout: 10_000
      )
    end
  end

  describe "a mock whose request assertions fail" do
    test "still serves the mock, never the upstream, and records the assertion failure", ctx do
      # The regression this pins: `RequestBodyAssertion` reports a JSON diff as
      # a MAP, the failure-logging line interpolated it into a string, the raise
      # was rescued by the codec as "no mock", and the request went to the REAL
      # upstream. Silently — every time the caller's payload drifted from the
      # recorded one (a timestamp in the body is enough).
      mock_body = ~s({"mocked":"despite-assertion"})

      {:ok, mock} =
        MockTest
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "reverse mock with body assertion #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 100,
          host_pattern: ctx.host,
          conditions: %{
            "2" => %{
              "type" => "path",
              "pattern" => "/mocked-drifted",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"},
          assertions: %{
            "request" => %{
              "assertions" => [
                %{
                  "id" => "auto-request-body-presence",
                  "type" => "request_body",
                  "operator" => "equals",
                  "normalize_json" => true,
                  "enabled" => true,
                  "value" => ~s({"created_date":"2026-08-25T11:50:50Z"})
                }
              ],
              "combinator" => "and",
              "enabled" => true,
              "groups" => [],
              "not" => false
            }
          }
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)

      hits_before = :counters.get(ctx.upstream.hits, 1)
      body = ~s({"created_date":"2026-08-25T14:07:03Z"})

      response =
        plain_request(
          ctx.http_port,
          "POST /mocked-drifted HTTP/1.1\r\nHost: #{ctx.host}\r\n" <>
            "Content-Type: application/json\r\nContent-Length: #{byte_size(body)}\r\n" <>
            "Connection: close\r\n\r\n" <> body
        )

      assert response =~ "HTTP/1.1 200"

      assert response =~ mock_body,
             "a failed request assertion must not withhold the mock, got: #{inspect(response)}"

      assert :counters.get(ctx.upstream.hits, 1) == hits_before,
             "the upstream must NOT be contacted just because an assertion failed"

      assert_eventually(
        fn ->
          rows =
            exchange_rows(
              ctx.tenant.id,
              "/mocked-drifted",
              "executed_test_id IS NOT NULL, executed_test_id, test_assertion_failed"
            )

          assert [[test_executed, executed_test_id, assertion_failed] | _] = rows,
                 "expected the mock-served exchange to be recorded"

          assert test_executed == true
          assert Ecto.UUID.load!(executed_test_id) == mock.id

          assert assertion_failed == true,
                 "the row must say the mock answered with failing assertions — " <>
                   "that is what colours the monitor badge"
        end,
        timeout: 10_000
      )
    end
  end

  describe "recording rate limit (FR-020 / existing semantics)" do
    test "rate-limit exceeded: the request is still proxied but no exchange is recorded", ctx do
      # Manual pause drives the same recording gate the automatic threshold
      # uses (RateLimitChecker.check_http_limit) and cannot auto-resume.
      :ok = RateLimitChecker.manual_pause(ctx.tenant.id, :http)
      on_exit(fn -> RateLimitChecker.manual_resume(ctx.tenant.id, :http) end)

      response =
        plain_request(
          ctx.http_port,
          "GET /not-recorded HTTP/1.1\r\nHost: #{ctx.host}\r\nConnection: close\r\n\r\n"
        )

      # Traffic unaffected: the upstream response still comes back.
      assert response =~ "HTTP/1.1 200"
      assert response =~ "reverse-upstream-body"

      # Give the async recorder ample time to (wrongly) persist, then assert
      # the exchange was NOT recorded.
      Process.sleep(2_000)

      assert exchange_rows(ctx.tenant.id, "/not-recorded", "id") == [],
             "a rate-limited exchange must not be recorded (traffic proxied, row skipped)"
    end
  end

  # ── recording query helpers ──────────────────────────────────────────────

  defp exchange_rows(tenant_id, url_fragment, cols) do
    traffic_query(
      "SELECT " <> cols <> " FROM http_exchanges WHERE tenant_id = $1 AND url LIKE $2",
      [Ecto.UUID.dump!(tenant_id), "%" <> url_fragment <> "%"]
    )
  end

  defp traffic_query(sql, params) do
    case TrafficRepo.query(sql, params) do
      {:ok, %{rows: rows}} ->
        rows

      {:error, _} ->
        # Treat query errors (e.g. the `direction` column before its migration
        # lands) as "no rows yet" so assert_eventually reports a clean failure.
        []
    end
  end

  # ── plain / TLS clients ──────────────────────────────────────────────────

  defp plain_request(port, request) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5_000)
    :ok = :gen_tcp.send(sock, request)
    response = tcp_recv_all(sock, <<>>)
    :gen_tcp.close(sock)
    response
  end

  defp tcp_recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} -> tcp_recv_all(sock, acc <> bytes)
      {:error, :closed} -> acc
      {:error, _} -> acc
    end
  end

  # Read one keep-alive HTTP/1.1 response: head + Content-Length body.
  defp ssl_recv_response(sock, acc \\ <<>>) do
    if response_complete?(acc) do
      acc
    else
      case :ssl.recv(sock, 0, 5_000) do
        {:ok, bytes} ->
          ssl_recv_response(sock, acc <> bytes)

        {:error, reason} ->
          flunk("TLS response recv failed: #{inspect(reason)} (got: #{inspect(acc)})")
      end
    end
  end

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [head, body] ->
        if bytes =~ ~r/transfer-encoding:\s*chunked/i do
          String.contains?(body, "0\r\n\r\n")
        else
          byte_size(body) >= content_length_of(head)
        end

      _ ->
        false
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

  # ── raw HTTP/1.1 upstream (also the mock-scenario connect spy) ───────────

  defp start_h1_upstream(body) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    hits = :counters.new(1, [])

    spawn(fn -> h1_accept_loop(listener, hits, body) end)

    %{listener: listener, port: port, hits: hits, body: body}
  end

  defp h1_accept_loop(listener, hits, body) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        :counters.add(hits, 1, 1)

        handler =
          spawn(fn ->
            receive do
              {:go, s} -> h1_serve_loop(s, body)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, {:go, sock})
          {:error, _} -> :gen_tcp.close(sock)
        end

        h1_accept_loop(listener, hits, body)

      {:error, _} ->
        :ok
    end
  end

  defp h1_serve_loop(sock, body) do
    case read_h1_request(sock, <<>>) do
      :closed ->
        :ok

      {:ok, _head} ->
        resp =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: text/plain\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: keep-alive\r\n\r\n" <> body

        _ = :gen_tcp.send(sock, resp)
        h1_serve_loop(sock, body)
    end
  end

  defp read_h1_request(sock, acc) do
    case :binary.match(acc, "\r\n\r\n") do
      {idx, 4} ->
        head = binary_part(acc, 0, idx)
        rest_start = idx + 4
        rest = binary_part(acc, rest_start, byte_size(acc) - rest_start)
        cl = content_length_of(head)
        :ok = read_body_exact(sock, byte_size(rest), cl)
        {:ok, head}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, bytes} -> read_h1_request(sock, acc <> bytes)
          {:error, _} -> :closed
        end
    end
  end

  defp read_body_exact(_sock, have, want) when have >= want, do: :ok

  defp read_body_exact(sock, have, want) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, bytes} -> read_body_exact(sock, have + byte_size(bytes), want)
      {:error, _} -> :ok
    end
  end
end
