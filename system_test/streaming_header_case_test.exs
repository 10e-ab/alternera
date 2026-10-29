# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingHeaderCaseTest do
  @moduledoc """
  Acceptance Scenario 1 (spec § 021-implement-a-byte): Caddy with case-sensitive
  matcher accepts `Connection: Upgrade` from byte-faithful proxy.

  This is the original Caddy bug — passing it is the primary success criterion
  for this feature (FR-001, FR-011).

  `Connection` itself no longer reaches the upstream on a plain request: it
  is hop-by-hop, and since F6 (`docs/CONFORMANCE_FINDINGS.md`) the proxy drops
  it and every field it names. The test checks that the headers it does
  forward keep their case, and that `Connection` stops at the proxy.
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

  test "request header case is preserved through the byte-faithful path" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "GET /case HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingCaseTest/1.0\r\n",
        "Accept-Encoding: GZIP, Deflate\r\n",
        "Connection: Upgrade, KeepAlive\r\n",
        "X-Custom-MixedCase-Header: HelloWorld\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _resp = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)

    assert String.contains?(upstream_bytes, "GET /case HTTP/1.1"),
           "Upstream missing request line. Got:\n#{inspect(upstream_bytes)}"

    [
      "User-Agent:",
      "Accept-Encoding: GZIP, Deflate",
      "X-Custom-MixedCase-Header: HelloWorld"
    ]
    |> Enum.each(fn expected ->
      assert String.contains?(upstream_bytes, expected),
             "Upstream missing #{inspect(expected)}.\nReceived:\n#{upstream_bytes}"
    end)

    # `Connection` is hop-by-hop: it, and every field it names, stops at the
    # proxy (RFC 9110 §7.6.1, docs/CONFORMANCE_FINDINGS.md F6).
    refute String.contains?(String.downcase(upstream_bytes), "connection:"),
           "Connection reached the upstream.\nReceived:\n#{upstream_bytes}"

    refute String.contains?(upstream_bytes, "user-agent:"),
           "Header name was lower-cased — byte-faithful path must preserve case"

    refute String.contains?(upstream_bytes, "x-custom-mixedcase-header:"),
           "Custom header was lower-cased — byte-faithful path must preserve case"
  end
end

ExUnit.run()
