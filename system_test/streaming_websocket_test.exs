Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingWebsocketTest do
  @moduledoc """
  FR-011 (spec § 021-implement-a-byte): WebSocket handshake byte fidelity.

  The byte-faithful path must forward the `Upgrade`, `Connection`,
  `Sec-WebSocket-Key`, and `Sec-WebSocket-Version` headers verbatim with
  original case so case-sensitive servers (e.g. some Caddy configs) accept
  the upgrade.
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

  test "WebSocket handshake headers reach upstream verbatim" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    ws_key = :crypto.strong_rand_bytes(16) |> Base.encode64()

    request =
      [
        "GET /ws HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Upgrade: websocket\r\n",
        "Connection: Upgrade\r\n",
        "Sec-WebSocket-Key: #{ws_key}\r\n",
        "Sec-WebSocket-Version: 13\r\n",
        "Origin: https://example.com\r\n",
        "User-Agent: BFWebsocket/1.0\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    [
      "Upgrade: websocket",
      "Connection: Upgrade",
      "Sec-WebSocket-Key: #{ws_key}",
      "Sec-WebSocket-Version: 13"
    ]
    |> Enum.each(fn expected ->
      assert String.contains?(upstream_bytes, expected),
             "Upstream missing #{inspect(expected)}.\nReceived:\n#{upstream_bytes}"
    end)

    refute String.contains?(upstream_bytes, "upgrade: websocket"),
           "Header name `Upgrade` was lower-cased — must preserve case for WS handshake"

    refute String.contains?(upstream_bytes, "sec-websocket-key:"),
           "Header name `Sec-WebSocket-Key` was lower-cased — must preserve case"

    refute String.contains?(upstream_bytes, "sec-websocket-version:"),
           "Header name `Sec-WebSocket-Version` was lower-cased — must preserve case"
  end
end

ExUnit.run()
