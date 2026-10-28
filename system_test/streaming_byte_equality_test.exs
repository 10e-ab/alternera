Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingByteEqualityTest do
  @moduledoc """
  Acceptance Scenario 9 (spec § 021-implement-a-byte): operator can verify
  byte equality. We use a synthetic upstream that records exact bytes
  received and compare to bytes the client sent.

  For non-mutated, non-mocked requests, the captured upstream bytes must
  equal the client request bytes verbatim.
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

  test "client request bytes equal upstream request bytes" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    body = "the quick brown fox jumps over the lazy dog"

    request =
      [
        "POST /equality HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFEquality/1.0\r\n",
        "Content-Type: text/plain\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "X-Marker: 0xDEADBEEF\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert upstream_bytes == request, """
    Byte-equality violated.

    Sent (#{byte_size(request)} bytes):
    #{inspect(request)}

    Received (#{byte_size(upstream_bytes)} bytes):
    #{inspect(upstream_bytes)}
    """
  end

  test "byte equality with binary body containing arbitrary bytes" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    body = :crypto.strong_rand_bytes(2048)

    request =
      [
        "POST /bin HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert upstream_bytes == request,
           "Binary body byte-equality violated. " <>
             "sent_size=#{byte_size(request)} got_size=#{byte_size(upstream_bytes)}"
  end
end

ExUnit.run()
