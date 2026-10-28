Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHttpsTlsFailureTest do
  @moduledoc """
  T051 / FR-019b: when the upstream presents a certificate that the tenant's
  CA settings cannot verify, the byte-faithful HTTPS path MUST return an
  appropriate error to the client (502) rather than forwarding cleartext or
  hanging.

  Recording the precise handshake-failure reason is T059 work (recorder TLS
  metadata); this test only asserts the observable 502.

  Sequence:
    1. Tenant has `verify_peer` and `localhost` is NOT on the skip list.
    2. Test starts a TLS upstream with a self-signed cert (CN=localhost).
    3. Test opens a CONNECT-MITM tunnel to the proxy — this succeeds; the
       inbound TLS handshake uses the MITM cert and the test client uses
       `verify_none`.
    4. Test sends an HTTP/1.1 request inside the tunnel.
    5. Proxy attempts `:ssl.connect` to upstream → handshake fails because
       the self-signed cert is not trusted under the tenant's CA settings.
    6. Proxy responds 502 inside the tunnel.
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
    tenant = SystemTestHelper.get_system_test_tenant()
    # Force verify_peer with no skip hosts — upstream's self-signed cert must be rejected.
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: "verify_peer",
        ssl_skip_verification_hostnames: []
      })

    Process.sleep(200)

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()

      SystemTestHelper.update_tenant_via_api(tenant.id, %{
        ssl_verification_mode: "verify_peer",
        ssl_skip_verification_hostnames: []
      })

      Process.sleep(100)
    end)

    %{tenant: tenant}
  end

  test "untrusted upstream cert under verify_peer → 502 over HTTPS byte-faithful" do
    {upstream_port, server_task} = BF.start_tls_capture_upstream()

    request =
      [
        "GET /tls-failure HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: BFHttpsTlsFailure/1.0\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    response = BF.recv_tls_response(ssl_sock, 5_000)
    :ssl.close(ssl_sock)

    # The capture-upstream task may have accepted the TCP connection but the TLS
    # handshake fails before any application bytes are exchanged. Drain it so it
    # doesn't leak as an orphan task.
    _ = Task.yield(server_task, 1_000) || Task.shutdown(server_task, :brutal_kill)

    assert is_binary(response) and byte_size(response) > 0,
           "Expected an HTTP response from the proxy on TLS handshake failure, got: #{inspect(response)}"

    assert String.starts_with?(response, "HTTP/1.1 502"),
           "Expected 502 status on upstream TLS handshake failure, got:\n#{response}"

    body =
      case :binary.split(response, "\r\n\r\n") do
        [_head, body] -> body
        _ -> ""
      end

    body_lower = String.downcase(body)

    has_tls_indicator =
      String.contains?(body_lower, "bad gateway") or
        String.contains?(body_lower, "tls") or
        String.contains?(body_lower, "ssl") or
        String.contains?(body_lower, "certificate") or
        String.contains?(body_lower, "handshake")

    assert has_tls_indicator,
           "Expected 502 body to indicate the upstream-side failure, got: #{inspect(String.slice(body, 0, 500))}"
  end
end

ExUnit.run()
