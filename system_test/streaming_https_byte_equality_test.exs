# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHttpsByteEqualityTest do
  @moduledoc """
  T048 / FR-019 over HTTPS: byte-equality of the application-layer stream
  inside a CONNECT-MITM tunnel.

  Mirrors `streaming_byte_equality_test.exs` for the HTTPS path. The
  client encrypts request bytes; the proxy terminates inbound TLS, runs
  byte-faithful forwarding inside the tunnel, and re-encrypts to the
  upstream. The upstream's TLS layer decrypts and we capture the resulting
  application bytes. Those bytes must equal the original cleartext request
  byte-for-byte (per FR-019, byte equality is defined at the application
  layer; outer TLS framing necessarily differs across the two legs).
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
    {:ok, _} = SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, ["localhost"])

    on_exit(fn ->
      tenant = SystemTestHelper.get_system_test_tenant()
      SystemTestHelper.update_tenant_ssl_skip_hosts(tenant, [])
    end)

    %{tenant: tenant}
  end

  test "mixed-case headers + text body are byte-equal through HTTPS byte-faithful" do
    body = "the quick brown fox jumps over the lazy dog"

    {upstream_port, server_task} = BF.start_tls_capture_upstream(body_bytes: byte_size(body))

    request =
      [
        "POST /equality HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "User-Agent: BFHttpsEquality/1.0\r\n",
        "Accept-Encoding: GZIP, Deflate\r\n",
        "Content-Type: text/plain\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Custom-Case: HelloWorld\r\n",
        "X-Marker: 0xDEADBEEF\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    _ = BF.recv_tls_response(ssl_sock, 3_000)
    :ssl.close(ssl_sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes),
           "TLS upstream did not return captured bytes. Got: #{inspect(upstream_bytes)}"

    assert upstream_bytes == request, """
    Application-layer byte-equality violated over HTTPS.

    Sent (#{byte_size(request)} bytes):
    #{inspect(request)}

    Received (#{byte_size(upstream_bytes)} bytes):
    #{inspect(upstream_bytes)}
    """
  end

  test "binary body with arbitrary bytes is byte-equal through HTTPS byte-faithful" do
    body = :crypto.strong_rand_bytes(2048)

    {upstream_port, server_task} = BF.start_tls_capture_upstream(body_bytes: byte_size(body))

    request =
      [
        "POST /bin HTTP/1.1\r\n",
        "Host: localhost:#{upstream_port}\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, ssl_sock} = BF.connect_https_proxy("localhost", upstream_port)
    :ok = :ssl.send(ssl_sock, request)
    _ = BF.recv_tls_response(ssl_sock, 3_000)
    :ssl.close(ssl_sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert is_binary(upstream_bytes),
           "TLS upstream did not return captured bytes. Got: #{inspect(upstream_bytes)}"

    assert upstream_bytes == request,
           "Binary body byte-equality violated over HTTPS. " <>
             "sent_size=#{byte_size(request)} got_size=#{byte_size(upstream_bytes)}"
  end
end

ExUnit.run()
