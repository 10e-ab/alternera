Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingNoInjectedHeadersTest do
  @moduledoc """
  Acceptance Scenario 2 (spec § 021-implement-a-byte): no `X-Forwarded-For`,
  `Via`, `X-Real-IP`, or `X-Forwarded-Proto` injected by the proxy on the
  byte-faithful path. The upstream must see only the headers the client sent
  (FR-002).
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

  test "no proxy-injected headers reach the upstream" do
    {upstream_port, server_task} = BF.start_capture_upstream()

    request =
      [
        "GET /noinject HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingNoInjectTest/1.0\r\n",
        "Accept: */*\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _ = BF.recv_response(sock, 3_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 10_000)
    [head, _body] = :binary.split(upstream_bytes, "\r\n\r\n")
    header_lines = head |> String.split("\r\n") |> Enum.drop(1)

    forbidden = ["x-forwarded-for", "x-forwarded-proto", "x-real-ip", "via", "forwarded"]

    Enum.each(forbidden, fn name ->
      refute Enum.any?(header_lines, fn line ->
               case String.split(line, ":", parts: 2) do
                 [n, _] -> String.downcase(String.trim(n)) == name
                 _ -> false
               end
             end),
             "Found injected header #{inspect(name)} in upstream request:\n#{head}"
    end)

    # Sanity: client headers did make it through.
    assert Enum.any?(header_lines, &String.starts_with?(&1, "User-Agent:")),
           "Expected User-Agent to reach upstream"
  end
end

ExUnit.run()
