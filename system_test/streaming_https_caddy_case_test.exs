# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHttpsCaddyCaseTest do
  @moduledoc """
  Acceptance Scenario 1a (spec § 021-implement-a-byte): Caddy with case-sensitive
  matcher accepts `Connection: Upgrade` from byte-faithful proxy over **HTTPS**.

  This is the original Caddy bug that motivated the entire feature — the
  reproduction is HTTPS, not plaintext. `streaming_header_case_test.exs`
  covers the plaintext side; this test covers the same property over an
  HTTPS-via-CONNECT-MITM tunnel and is required by FR-019f.

  Topology:

      raw client (test) --[CONNECT 127.0.0.1:<port>]-->
         proxy:8888 --[mint cert, terminate inbound TLS]-->
            byte-faithful inside tunnel --[:ssl.connect verify_none]-->
               raw TLS upstream that captures decrypted application bytes

  The test asserts that the application-layer bytes the upstream's TLS layer
  decrypts are identical to the bytes the test client's TLS layer encrypted —
  byte fidelity *inside* the TLS tunnel (FR-019) — except `Connection`, which
  is hop-by-hop and, since F6 (`docs/CONFORMANCE_FINDINGS.md`), stops at the
  proxy with every field it names.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  setup do
    # The TLS capture upstream uses a freshly-generated self-signed cert with
    # CN=localhost. The proxy must skip cert verification for that hostname or
    # it will reject the upstream's cert during the byte-faithful TLS handshake.
    tenant = SystemTestHelper.get_system_test_tenant()
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "request header case is preserved through byte-faithful HTTPS (CONNECT-MITM)", %{
    tenant: _tenant
  } do
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    request =
      [
        "GET /case HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: StreamingHttpsCaseTest/1.0\r\n",
        "Accept-Encoding: GZIP, Deflate\r\n",
        "Connection: Upgrade, KeepAlive\r\n",
        "X-Custom-MixedCase-Header: HelloWorld\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    _resp = BF.recv_tls_response(ssl_sock, 3_000)
    :ssl.close(ssl_sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes),
           "TLS upstream did not return captured bytes. Got: #{inspect(upstream_bytes)}"

    assert String.contains?(upstream_bytes, "GET /case HTTP/1.1"),
           "Upstream missing request line. Got:\n#{inspect(upstream_bytes)}"

    [
      "User-Agent:",
      "Accept-Encoding: GZIP, Deflate",
      "X-Custom-MixedCase-Header: HelloWorld"
    ]
    |> Enum.each(fn expected ->
      assert String.contains?(upstream_bytes, expected),
             "Upstream missing #{inspect(expected)} in HTTPS byte-faithful path.\nReceived:\n#{upstream_bytes}"
    end)

    # `Connection` is hop-by-hop: it, and every field it names, stops at the
    # proxy (RFC 9110 §7.6.1, docs/CONFORMANCE_FINDINGS.md F6).
    refute String.contains?(String.downcase(upstream_bytes), "connection:"),
           "Connection reached the upstream over HTTPS.\nReceived:\n#{upstream_bytes}"

    refute String.contains?(upstream_bytes, "user-agent:"),
           "Header name was lower-cased over HTTPS — byte-faithful path must preserve case"

    refute String.contains?(upstream_bytes, "x-custom-mixedcase-header:"),
           "Custom header was lower-cased over HTTPS — byte-faithful path must preserve case"

    refute String.contains?(upstream_bytes, "X-Forwarded-For"),
           "Proxy injected X-Forwarded-For on HTTPS byte-faithful path (FR-005 violation)"

    refute String.contains?(upstream_bytes, "X-Real-IP"),
           "Proxy injected X-Real-IP on HTTPS byte-faithful path (FR-005 violation)"

    refute String.contains?(upstream_bytes, "Via:"),
           "Proxy injected Via header on HTTPS byte-faithful path (FR-005 violation)"
  end
end

ExUnit.run()
