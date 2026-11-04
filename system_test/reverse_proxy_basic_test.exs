# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

# Start ExUnit before loading test modules
ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.ReverseEchoUpstream do
  @moduledoc """
  Minimal in-process HTTP/1.1 upstream for the reverse-proxy system tests.

  Listens on an ephemeral 127.0.0.1 port (the running proxy dials it back
  as the reverse site's fixed upstream) and answers every request with a
  JSON echo of what it received:

      {"method": ..., "target": ..., "headers": {...}, "body": ...}

  Header keys are downcased in the echo so tests can assert on the
  X-Forwarded-* trio without worrying about wire casing. Supports
  keep-alive (the proxy's upstream pool may reuse connections) and honors
  `Connection: close`.

  Deliberately NOT TestServer-based: the reverse site's upstream port is
  fixed at site-creation time (setup_all), so the upstream must live for
  the whole module on one stable port — TestServer instances are owned by
  the per-test process and would change ports between tests.
  """

  require Logger

  def start do
    owner = self()

    pid =
      spawn(fn ->
        case :gen_tcp.listen(0, [
               :binary,
               ip: {127, 0, 0, 1},
               packet: :raw,
               active: false,
               reuseaddr: true,
               backlog: 32
             ]) do
          {:ok, listen} ->
            {:ok, port} = :inet.port(listen)
            send(owner, {:reverse_echo_upstream, self(), {:ok, port}})
            accept_loop(listen)

          {:error, reason} ->
            Logger.error("[ReverseEchoUpstream] listen failed: #{inspect(reason)}")
            send(owner, {:reverse_echo_upstream, self(), {:error, reason}})
        end
      end)

    receive do
      {:reverse_echo_upstream, ^pid, {:ok, port}} -> {:ok, pid, port}
      {:reverse_echo_upstream, ^pid, {:error, reason}} -> {:error, reason}
    after
      5_000 -> {:error, :listen_timeout}
    end
  end

  def stop(pid) when is_pid(pid) do
    Process.exit(pid, :kill)
    :ok
  end

  defp accept_loop(listen) do
    case :gen_tcp.accept(listen) do
      {:ok, sock} ->
        handler =
          spawn(fn ->
            receive do
              :go -> serve(sock, <<>>)
            after
              5_000 -> :gen_tcp.close(sock)
            end
          end)

        case :gen_tcp.controlling_process(sock, handler) do
          :ok -> send(handler, :go)
          {:error, _} -> :gen_tcp.close(sock)
        end

        accept_loop(listen)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        Logger.error("[ReverseEchoUpstream] accept failed: #{inspect(reason)}")
        accept_loop(listen)
    end
  end

  defp serve(sock, buffer) do
    case read_request(sock, buffer) do
      {:ok, req, rest} ->
        body =
          Jason.encode!(%{
            "method" => req.method,
            "target" => req.target,
            "headers" => req.headers,
            "body" => req.body
          })

        response =
          "HTTP/1.1 200 OK\r\n" <>
            "Content-Type: application/json\r\n" <>
            "Content-Length: #{byte_size(body)}\r\n" <>
            "Connection: #{if req.close?, do: "close", else: "keep-alive"}\r\n\r\n" <>
            body

        case :gen_tcp.send(sock, response) do
          :ok ->
            if req.close? do
              :gen_tcp.close(sock)
            else
              serve(sock, rest)
            end

          {:error, _} ->
            :gen_tcp.close(sock)
        end

      {:error, :closed} ->
        :gen_tcp.close(sock)

      {:error, reason} ->
        Logger.warning("[ReverseEchoUpstream] read failed: #{inspect(reason)}")
        :gen_tcp.close(sock)
    end
  end

  # Reads one full request (head + Content-Length body) off the socket.
  defp read_request(sock, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [request_line | header_lines] = String.split(head, "\r\n")
        [method, target | _] = String.split(request_line, " ")

        headers =
          Map.new(header_lines, fn line ->
            case String.split(line, ":", parts: 2) do
              [k, v] -> {String.downcase(k), String.trim(v)}
              [k] -> {String.downcase(k), ""}
            end
          end)

        content_length = String.to_integer(Map.get(headers, "content-length", "0"))

        with {:ok, body, leftover} <- read_body(sock, rest, content_length) do
          close? = headers |> Map.get("connection", "") |> String.downcase() =~ "close"

          {:ok, %{method: method, target: target, headers: headers, body: body, close?: close?},
           leftover}
        end

      [_incomplete] ->
        case :gen_tcp.recv(sock, 0, 30_000) do
          {:ok, data} -> read_request(sock, buffer <> data)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp read_body(_sock, rest, len) when byte_size(rest) >= len do
    {:ok, binary_part(rest, 0, len), binary_part(rest, len, byte_size(rest) - len)}
  end

  defp read_body(sock, rest, len) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, data} -> read_body(sock, rest <> data, len)
      {:error, reason} -> {:error, reason}
    end
  end
end

defmodule AlterneraProxy.SystemTest.ReverseProxyBasicTest do
  @moduledoc """
  System tests for the reverse-proxy feature (026-reverse-proxy-support,
  T033). Automates quickstart.md §3–§7 against a LIVE server:

  1. Enables `reverse_proxy_enabled` for the System Test tenant via
     JSON:API (`PATCH /api/json/tenants/:id/reverse-proxy`).
  2. Generates a self-signed cert for `alternera-systest.local` in-process (x509
     library) and uploads it via
     `POST /api/json/tenants/:tid/server-certificates`.
  3. Creates a reverse site via
     `POST /api/json/tenants/:tid/reverse-sites` pointing at an in-test
     echo upstream (`ReverseEchoUpstream`) on 127.0.0.1.
  4. Drives raw HTTP/1.1 traffic against both reverse listeners and
     asserts the wire contract (relay, X-Forwarded-*, served certificate,
     421/405 refusals) plus recording (`direction: :reverse`).

  SKIP BEHAVIOR: the whole file self-skips (exit 0, "0 tests, 0 failures")
  when the reverse plain listener is not reachable, or when the tenant
  enable PATCH is refused for licensing — a disabled feature must not
  report as a failure. See the preflight section at the bottom of the
  file.

  NOTE on recording assertions: the test API (`/api/test/exchanges`) used
  by `SystemTestHelper.wait_for_exchange_by_test_id/3` does not expose the
  `direction` / `reverse_site_id` fields, so this file reads the exchange
  directly from the database (same pattern as the helper's own
  `database_get_exchanges` fallback — requires the proxy and this test to
  share a database, which is the standard local system-test setup).

  This test requires the proxy to be able to dial back to this machine on
  127.0.0.1 (the echo upstream), so it is local-only — it will not work
  against a remote PROXY_HOST.

  Run with:
      ./system_test/run_system_test.sh system_test/reverse_proxy_basic_test.exs

  Server prerequisites:
      ALTERNERA_REVERSE_PROXY_ENABLED=true (listeners on 8443/8080 by default) and
      the :reverse_proxy licensed feature enabled.
  """

  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SystemTest.ReverseEchoUpstream
  alias AlterneraProxy.SystemTest.SystemTestHelper
  alias X509.Certificate.Extension

  require Ash.Query
  require Logger

  @moduletag :reverse_proxy

  @hostname "alternera-systest.local"
  @unknown_hostname "alternera-nope.example"

  @reverse_http_port String.to_integer(
                       System.get_env("ALTERNERA_REVERSE_PROXY_HTTP_PORT") ||
                         System.get_env("REVERSE_PROXY_HTTP_PORT", "8080")
                     )
  @reverse_tls_port String.to_integer(
                      System.get_env("ALTERNERA_REVERSE_PROXY_TLS_PORT") ||
                        System.get_env("REVERSE_PROXY_TLS_PORT", "8443")
                    )
  @phoenix_host System.get_env("PHOENIX_HOST", "127.0.0.1")
  @phoenix_port String.to_integer(System.get_env("PHOENIX_PORT", "4000"))
  @json_api_base "http://#{@phoenix_host}:#{@phoenix_port}/api/json"

  # ── JSON:API helpers ──────────────────────────────────────────────────

  defp json_api_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"accept", "application/vnd.api+json"},
      {"content-type", "application/vnd.api+json"}
    ]
  end

  defp json_api_post(path, body, api_key) do
    Req.post!("#{@json_api_base}#{path}", json: body, headers: json_api_headers(api_key))
  end

  defp json_api_delete(path, api_key) do
    Req.delete!("#{@json_api_base}#{path}", headers: json_api_headers(api_key))
  end

  # Also used by the preflight section at the bottom of the file.
  def set_tenant_reverse_proxy_enabled(tenant_id, api_key, enabled?) do
    body = %{
      data: %{
        type: "tenant",
        id: tenant_id,
        attributes: %{reverse_proxy_enabled: enabled?}
      }
    }

    Req.patch!("#{@json_api_base}/tenants/#{tenant_id}/reverse-proxy",
      json: body,
      headers: json_api_headers(api_key)
    )
  end

  # ── Raw HTTP/1.1 clients (Host/SNI control needs raw sockets) ─────────

  defp plain_roundtrip(request) do
    {:ok, sock} =
      :gen_tcp.connect(~c"127.0.0.1", @reverse_http_port, [:binary, active: false], 5_000)

    :ok = :gen_tcp.send(sock, request)
    raw = recv_all(:gen_tcp, sock, <<>>)
    :gen_tcp.close(sock)
    parse_response(raw)
  end

  defp tls_connect(sni_hostname) do
    # Intentionally local: this dials the reverse-proxy listener (a separate
    # feature/port), not the forward proxy — PROXY_HOST does not apply here.
    :ssl.connect(
      ~c"127.0.0.1",
      @reverse_tls_port,
      [
        :binary,
        active: false,
        verify: :verify_none,
        server_name_indication: String.to_charlist(sni_hostname)
      ],
      8_000
    )
  end

  defp tls_roundtrip(sock, request) do
    :ok = :ssl.send(sock, request)
    raw = recv_all(:ssl, sock, <<>>)
    :ssl.close(sock)
    parse_response(raw)
  end

  # All test requests carry `Connection: close`, so the response is
  # close-delimited — read until the peer closes.
  defp recv_all(transport, sock, acc) do
    case transport.recv(sock, 0, 10_000) do
      {:ok, data} -> recv_all(transport, sock, acc <> data)
      {:error, _closed_or_timeout} -> acc
    end
  end

  defp parse_response(<<>>), do: {:error, :empty_response}

  defp parse_response(raw) do
    case :binary.split(raw, "\r\n\r\n") do
      [head, body] ->
        [status_line | header_lines] = String.split(head, "\r\n")
        [_http_version, status | _] = String.split(status_line, " ")

        headers =
          Map.new(header_lines, fn line ->
            case String.split(line, ":", parts: 2) do
              [k, v] -> {String.downcase(k), String.trim(v)}
              [k] -> {String.downcase(k), ""}
            end
          end)

        {:ok, String.to_integer(status), headers, body}

      _ ->
        {:error, {:incomplete_response, raw}}
    end
  end

  defp get_request(path, host, test_id) do
    "GET #{path} HTTP/1.1\r\n" <>
      "host: #{host}\r\n" <>
      "x-test-request-id: #{test_id}\r\n" <>
      "accept: application/json\r\n" <>
      "connection: close\r\n\r\n"
  end

  defp new_test_id(label), do: "alternera-#{label}-#{System.unique_integer([:positive])}"

  # ── Certificate helpers ───────────────────────────────────────────────

  defp generate_self_signed_cert(hostname) do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=#{hostname}",
        template: :server,
        extensions: [
          subject_alt_name: Extension.subject_alt_name([hostname])
        ]
      )

    fingerprint = cert |> X509.Certificate.to_der() |> sha256_fingerprint()

    %{
      cert_pem: X509.Certificate.to_pem(cert),
      key_pem: X509.PrivateKey.to_pem(key),
      fingerprint: fingerprint
    }
  end

  # Same format the server derives: uppercase hex, colon-separated
  # (AlterneraProxy.SSL.ServerCertificateValidation.fingerprint/1).
  defp sha256_fingerprint(der) do
    :sha256
    |> :crypto.hash(der)
    |> Base.encode16(case: :upper)
    |> String.to_charlist()
    |> Enum.chunk_every(2)
    |> Enum.map_join(":", &List.to_string/1)
  end

  # ── Recording lookup (direct DB read — see moduledoc) ─────────────────

  defp wait_for_reverse_exchange(tenant_id, test_id, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_reverse_exchange(tenant_id, test_id, deadline)
  end

  defp do_wait_for_reverse_exchange(tenant_id, test_id, deadline) do
    case fetch_reverse_exchange(tenant_id, test_id) do
      nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(200)
          do_wait_for_reverse_exchange(tenant_id, test_id, deadline)
        else
          nil
        end

      exchange ->
        exchange
    end
  end

  defp fetch_reverse_exchange(tenant_id, test_id) do
    cutoff = DateTime.from_unix!(System.os_time(:second) - 300)

    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.filter(requested_at >= ^cutoff)
         |> Ash.Query.filter(direction == :reverse)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(50)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, exchanges} ->
        Enum.find(exchanges, fn ex ->
          # Header keys are stored original-case — look up case-insensitively.
          (ex.request_headers || %{})
          |> Enum.any?(fn {k, v} ->
            String.downcase(k) == "x-test-request-id" and
              String.contains?(to_string(v), test_id)
          end)
        end)

      {:error, error} ->
        Logger.error("Failed to read reverse exchanges from database: #{inspect(error)}")
        nil
    end
  end

  # ── Setup ─────────────────────────────────────────────────────────────

  setup_all do
    tenant = SystemTestHelper.get_system_test_tenant()
    api_key = SystemTestHelper.get_system_test_api_key()

    # The preflight section (bottom of file) already flipped
    # reverse_proxy_enabled on (that PATCH doubles as the license probe)
    # and stashed the original value for restoration here.
    original_enabled =
      Application.get_env(:alternera_proxy, :__reverse_proxy_test_original_enabled__, false)

    # Cleanup is registered piecewise, immediately after each resource comes
    # into existence, so a failing assert below can't leak already-created
    # resources against the live server. on_exit callbacks run LIFO, which
    # yields the required order: site delete → cert delete (409
    # certificate_in_use otherwise) → upstream stop → flag restore.
    on_exit(fn ->
      restore = set_tenant_reverse_proxy_enabled(tenant.id, api_key, original_enabled)

      if restore.status != 200 do
        Logger.error(
          "Failed to restore tenant reverse_proxy_enabled=#{original_enabled}: " <>
            "#{restore.status} #{inspect(restore.body)}"
        )
      end
    end)

    {:ok, upstream_pid, upstream_port} = ReverseEchoUpstream.start()
    Logger.info("[ReverseProxyBasicTest] echo upstream listening on 127.0.0.1:#{upstream_port}")

    on_exit(fn -> ReverseEchoUpstream.stop(upstream_pid) end)

    # Upload the server certificate (quickstart §3).
    cert_material = generate_self_signed_cert(@hostname)

    cert_resp =
      json_api_post(
        "/tenants/#{tenant.id}/server-certificates",
        %{
          data: %{
            type: "server_certificate",
            attributes: %{
              name: "alternera-systest-cert-#{System.unique_integer([:positive])}",
              cert_pem: cert_material.cert_pem,
              key_pem: cert_material.key_pem
            }
          }
        },
        api_key
      )

    assert cert_resp.status == 201,
           "server-certificate upload failed: #{cert_resp.status} #{inspect(cert_resp.body)}"

    cert_id = cert_resp.body["data"]["id"]
    cert_attrs = cert_resp.body["data"]["attributes"]

    on_exit(fn ->
      cert_del =
        json_api_delete("/tenants/#{tenant.id}/server-certificates/#{cert_id}", api_key)

      if cert_del.status not in [200, 204, 404] do
        Logger.error(
          "Failed to delete server certificate #{cert_id}: #{cert_del.status} #{inspect(cert_del.body)}"
        )
      end
    end)

    assert @hostname in (cert_attrs["subjects"] || []),
           "uploaded cert subjects #{inspect(cert_attrs["subjects"])} missing #{@hostname}"

    # Key material must never be echoed back (contract).
    refute Map.has_key?(cert_attrs, "key_pem"),
           "server-certificate response must not contain key material"

    # Create the reverse site (quickstart §4).
    site_resp =
      json_api_post(
        "/tenants/#{tenant.id}/reverse-sites",
        %{
          data: %{
            type: "reverse_site",
            attributes: %{
              name: "alternera-systest-site-#{System.unique_integer([:positive])}",
              hostnames: [@hostname],
              upstream_scheme: "http",
              upstream_host: "127.0.0.1",
              upstream_port: upstream_port,
              server_certificate_id: cert_id
            }
          }
        },
        api_key
      )

    assert site_resp.status == 201,
           "reverse-site create failed: #{site_resp.status} #{inspect(site_resp.body)}"

    site_id = site_resp.body["data"]["id"]

    on_exit(fn ->
      site_del = json_api_delete("/tenants/#{tenant.id}/reverse-sites/#{site_id}", api_key)

      if site_del.status not in [200, 204, 404] do
        Logger.error(
          "Failed to delete reverse site #{site_id}: #{site_del.status} #{inspect(site_del.body)}"
        )
      end
    end)

    # SiteCache refresh is synchronous with the write on the serving node;
    # small settle margin for good measure.
    Process.sleep(300)

    %{
      tenant: tenant,
      api_key: api_key,
      upstream_port: upstream_port,
      cert_id: cert_id,
      site_id: site_id,
      uploaded_fingerprint: cert_attrs["fingerprint_sha256"],
      local_fingerprint: cert_material.fingerprint
    }
  end

  # ── Tests (quickstart §5) ─────────────────────────────────────────────

  describe "plain-HTTP reverse listener" do
    test "routes by Host to the site upstream and injects X-Forwarded-*" do
      test_id = new_test_id("plain")

      {:ok, status, _headers, body} =
        plain_roundtrip(get_request("/alternera-basic/hello?q=1", @hostname, test_id))

      assert status == 200, "expected 200 relayed from echo upstream, got #{status}: #{body}"

      echo = Jason.decode!(body)
      assert echo["method"] == "GET"

      # Origin-form request target reaches the upstream unchanged.
      assert echo["target"] == "/alternera-basic/hello?q=1"

      upstream_headers = echo["headers"]

      # host_header_policy defaults to :preserve.
      assert upstream_headers["host"] == @hostname

      # forward_headers defaults to true → X-Forwarded-* trio (FR-011).
      assert upstream_headers["x-forwarded-for"] =~ "127.0.0.1",
             "X-Forwarded-For missing/wrong at upstream: #{inspect(upstream_headers)}"

      assert upstream_headers["x-forwarded-proto"] == "http"
      assert upstream_headers["x-forwarded-host"] == @hostname
    end

    test "unknown Host is refused with generic 421" do
      test_id = new_test_id("unknown-host")

      {:ok, status, headers, _body} =
        plain_roundtrip(get_request("/", @unknown_hostname, test_id))

      assert status == 421, "unknown Host must get a generic 421, got #{status}"
      assert headers["connection"] == "close"
    end

    test "CONNECT is refused with 405 (never a tunnel)" do
      request =
        "CONNECT example.com:443 HTTP/1.1\r\n" <>
          "host: example.com:443\r\n\r\n"

      {:ok, status, _headers, _body} = plain_roundtrip(request)
      assert status == 405, "CONNECT on the reverse listener must get 405, got #{status}"
    end
  end

  describe "TLS reverse listener" do
    @describetag :reverse_tls

    test "SNI serves the uploaded certificate and relays to the upstream", ctx do
      {:ok, sock} = tls_connect(@hostname)

      # The presented leaf must be exactly the uploaded certificate.
      {:ok, peer_der} = :ssl.peercert(sock)
      presented_fingerprint = sha256_fingerprint(peer_der)

      assert presented_fingerprint == ctx.local_fingerprint,
             "served certificate fingerprint does not match the generated cert"

      assert presented_fingerprint == ctx.uploaded_fingerprint,
             "served certificate fingerprint does not match the API-reported fingerprint_sha256"

      test_id = new_test_id("tls")

      {:ok, status, _headers, body} =
        tls_roundtrip(sock, get_request("/alternera-basic/tls-hello", @hostname, test_id))

      assert status == 200, "expected 200 relayed over TLS, got #{status}: #{body}"

      echo = Jason.decode!(body)
      assert echo["target"] == "/alternera-basic/tls-hello"

      upstream_headers = echo["headers"]
      assert upstream_headers["host"] == @hostname
      assert upstream_headers["x-forwarded-proto"] == "https"
      assert upstream_headers["x-forwarded-for"] =~ "127.0.0.1"
    end

    test "unknown SNI aborts the handshake without serving any certificate" do
      case tls_connect(@unknown_hostname) do
        {:error, reason} ->
          Logger.info("Unknown SNI correctly refused: #{inspect(reason)}")
          assert true

        {:ok, sock} ->
          # A completed handshake means a certificate was served for an
          # unknown hostname — an FR-004 violation.
          {:ok, peer_der} = :ssl.peercert(sock)
          :ssl.close(sock)

          flunk(
            "TLS handshake for unknown SNI #{@unknown_hostname} completed and served " <>
              "a certificate (fingerprint #{sha256_fingerprint(peer_der)}) — expected " <>
              "handshake abort with no certificate (FR-004)"
          )
      end
    end
  end

  describe "recording (quickstart §6)" do
    test "reverse exchange is recorded with direction :reverse and site attribution", ctx do
      test_id = new_test_id("recording")

      {:ok, status, _headers, _body} =
        plain_roundtrip(get_request("/alternera-basic/recorded", @hostname, test_id))

      assert status == 200

      exchange = wait_for_reverse_exchange(ctx.tenant.id, test_id, 10_000)

      assert exchange != nil,
             "no exchange with direction=:reverse and x-test-request-id=#{test_id} was " <>
               "recorded for tenant #{ctx.tenant.id} within 10s"

      assert exchange.direction == :reverse
      assert exchange.reverse_site_id == ctx.site_id
      assert exchange.status_code == 200
      assert exchange.url =~ "/alternera-basic/recorded"
    end
  end
end

# ── Preflight (skip-not-fail when the feature is off) ────────────────────
#
# Runs after module definition, before ExUnit.run/0. Two skip conditions:
#
#   1. Reverse plain listener not reachable → the installation flag is off
#      (ALTERNERA_REVERSE_PROXY_ENABLED != true) or the ports differ.
#   2. Tenant enable PATCH refused for licensing → ports are open but the
#      :reverse_proxy licensed feature is off.
#
# Both print a skip banner plus a "0 tests, 0 failures" line (so the
# runner's count parser tallies zeros) and exit 0 — a disabled feature
# must not report as a failure.

alias AlterneraProxy.SystemTest.ReverseProxyBasicTest
alias AlterneraProxy.SystemTest.SystemTestHelper

reverse_http_port =
  String.to_integer(
    System.get_env("ALTERNERA_REVERSE_PROXY_HTTP_PORT") ||
      System.get_env("REVERSE_PROXY_HTTP_PORT", "8080")
  )

reverse_tls_port =
  String.to_integer(
    System.get_env("ALTERNERA_REVERSE_PROXY_TLS_PORT") ||
      System.get_env("REVERSE_PROXY_TLS_PORT", "8443")
  )

skip = fn message ->
  IO.puts("""

  SKIPPED: #{Path.basename(__ENV__.file)}
  #{message}
  """)

  IO.puts("0 tests, 0 failures")
  System.halt(0)
end

port_reachable? = fn port ->
  case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
    {:ok, sock} ->
      :gen_tcp.close(sock)
      true

    {:error, _} ->
      false
  end
end

unless port_reachable?.(reverse_http_port) do
  skip.(
    "reverse proxy not enabled on target server — plain listener not reachable on " <>
      "127.0.0.1:#{reverse_http_port}. Start the server with ALTERNERA_REVERSE_PROXY_ENABLED=true " <>
      "(+ the :reverse_proxy license) or set ALTERNERA_REVERSE_PROXY_HTTP_PORT/ALTERNERA_REVERSE_PROXY_TLS_PORT " <>
      "to match its configuration."
  )
end

# License probe: flipping reverse_proxy_enabled false→true requires the
# :reverse_proxy licensed feature. Stash the original value so setup_all's
# on_exit can restore it.
tenant = SystemTestHelper.get_system_test_tenant()
api_key = SystemTestHelper.get_system_test_api_key()

Application.put_env(
  :alternera_proxy,
  :__reverse_proxy_test_original_enabled__,
  tenant.reverse_proxy_enabled == true
)

enable_resp = ReverseProxyBasicTest.set_tenant_reverse_proxy_enabled(tenant.id, api_key, true)

case enable_resp do
  %{status: 200} ->
    :ok

  %{status: status, body: body} ->
    if inspect(body) =~ ~r/licens/i do
      skip.(
        "reverse proxy ports are open but the :reverse_proxy feature is not licensed on " <>
          "the target server (PATCH /tenants/:id/reverse-proxy -> #{status}). Enable the " <>
          "license (config :alternera_proxy, :pro, true) and restart the server."
      )
    else
      raise "Failed to enable reverse_proxy_enabled for the System Test tenant: " <>
              "#{status} #{inspect(body)}"
    end
end

unless port_reachable?.(reverse_tls_port) do
  IO.puts(
    "NOTE: reverse TLS listener not reachable on 127.0.0.1:#{reverse_tls_port} — " <>
      "excluding :reverse_tls tests"
  )

  ExUnit.configure(exclude: [:reverse_tls])
end

# Run the tests and exit with proper code
%{failures: failures} = ExUnit.run()
System.halt(min(failures, 1))
