Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingKeepAliveTest do
  @moduledoc """
  Acceptance Scenario 6 (spec § 021-implement-a-byte): a client opens an
  HTTP/1.1 keep-alive connection and sends multiple requests. Each request
  is independently forwarded byte-faithful over a single re-used upstream
  connection (FR-006, 1:1 inbound→upstream connection mapping).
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

  test "two requests on one inbound connection reuse one upstream connection" do
    {upstream_port, server_task} = BF.start_keepalive_upstream(2)

    {:ok, sock} = BF.connect_proxy()

    req1 =
      [
        "GET /one HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFKeepAlive/1\r\n",
        "X-Req-Id: first\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    :ok = :gen_tcp.send(sock, req1)
    {:ok, resp1} = read_one_response(sock, 5_000)
    assert resp1 =~ "200"

    req2 =
      [
        "GET /two HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: BFKeepAlive/2\r\n",
        "X-Req-Id: second\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    :ok = :gen_tcp.send(sock, req2)
    {:ok, resp2} = read_one_response(sock, 5_000)
    assert resp2 =~ "200"

    :gen_tcp.close(sock)

    captured = Task.await(server_task, 10_000)

    assert is_list(captured),
           "Upstream task did not return a list of requests, got #{inspect(captured)}"

    assert length(captured) == 2,
           "Expected 2 requests on a single upstream connection, got #{length(captured)}: " <>
             inspect(captured)

    [first, second] = captured

    assert String.contains?(first, "GET /one HTTP/1.1")
    assert String.contains?(first, "X-Req-Id: first")

    assert String.contains?(second, "GET /two HTTP/1.1")
    assert String.contains?(second, "X-Req-Id: second")
  end

  defp read_one_response(sock, timeout) do
    do_read_response(sock, <<>>, timeout)
  end

  defp do_read_response(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, data} ->
        new_acc = acc <> data

        case parse_response_complete(new_acc) do
          :complete -> {:ok, new_acc}
          :incomplete -> do_read_response(sock, new_acc, timeout)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_response_complete(buf) do
    case :binary.split(buf, "\r\n\r\n") do
      [_only] ->
        :incomplete

      [headers, body] ->
        cl =
          headers
          |> String.split("\r\n")
          |> Enum.find_value(0, fn line ->
            case String.split(line, ":", parts: 2) do
              [n, v] ->
                if String.downcase(String.trim(n)) == "content-length" do
                  v |> String.trim() |> String.to_integer()
                else
                  nil
                end

              _ ->
                nil
            end
          end)

        if byte_size(body) >= cl, do: :complete, else: :incomplete
    end
  end
end

ExUnit.run()
