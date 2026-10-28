Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingBodyMatcherOverCapUrlMockTest do
  @moduledoc """
  Over-cap body with a URL-only mock match.

  The tenant allows body matching and has two mocks that match the same
  URL: one with a body condition, tried first, and a URL-only one behind it.
  The body decides between them, so the request is a candidate for reading
  its body. When the body exceeds `body_match_max_bytes`, the proxy must:

    1. Not match on the body: the body condition fails, and `:skipped`
       telemetry fires once (`reason: :over_cap`).
    2. Match the request on its head, so the URL-only mock fires.
    3. Drain the inbound body (so keep-alive can survive) and serve the
       URL-mock response to the client without contacting upstream.
    4. Continue serving the next pipelined request on the same socket.

  Tests cover:
    - chunked over-cap with URL match → mock fires; no upstream contact;
      keep-alive holds for a second request (#5).
    - length over-cap with URL match → same expectations (#7).
  """
  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.RemoteTelemetry
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()
  # The body match cap is 64 KiB; pick a body comfortably above it.
  @over_cap_size 1_500_000
  @mock_path_prefix "/api/url-mock-"

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)

    # Body-condition mock active for the whole file, ahead of the URL-only
    # mocks the tests create (priority 1 against their 2) and matching the
    # same URLs. Its body condition is designed to never match
    # (`$.action == "__never_match__"`); on over-cap requests it is not
    # evaluated at all and the URL-only mock fires.
    {:ok, body_matcher_mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Over-cap body inspection driver (never fires)",
          priority: 1,
          conditions: %{
            "url" => %{
              "type" => "url",
              "operator" => "contains",
              "pattern" => @mock_path_prefix
            },
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.action",
              "expected_value" => "__never_match__"
            }
          },
          status_code: 200,
          response_text_body: ~s({"never":"fires"})
        },
        api_key
      )

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: true,
        body_match_max_bytes: 65_536
      })

    on_exit(fn ->
      delete_test(@tenant_id, body_matcher_mock.id, api_key)
      # The tenant is shared with every other system test file.
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_matching_enabled: false})
    end)

    # Allow the test list cache to pick the mock up before the first request.
    Process.sleep(300)

    {:ok, api_key: api_key}
  end

  setup do
    handler_id = "streaming-body-matcher-over-cap-url-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:alternera_proxy, :streaming, :body_inspection, :skipped],
        [:alternera_proxy, :streaming, :body_inspection, :buffered]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)
    _ = RemoteTelemetry.drain(0)

    :ok
  end

  test "chunked over-cap with URL-only mock: mock fires, upstream untouched, keep-alive survives",
       %{api_key: api_key} do
    mock_path = "#{@mock_path_prefix}chunked-overcap-#{System.unique_integer([:positive])}"
    mock_body = ~s({"mock":"chunked-url-fired"})

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "URL-only mock for over-cap chunked #{mock_path}",
          priority: 2,
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(300)

    {sentinel_port, sentinel_task} = start_sentinel_listener()

    body = build_large_json(@over_cap_size)

    request1 =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Content-Type: application/json\r\n",
        "Transfer-Encoding: chunked\r\n",
        "\r\n",
        encode_chunked(body, chunk_size: 16_384)
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request1)

    response1 = recv_one_response(sock, 15_000)

    assert response1 =~ "200", "Expected 200 from URL mock, got:\n#{response1}"

    assert String.contains?(response1, mock_body),
           "URL mock body missing from response 1:\n#{response1}"

    sentinel_result = Task.await(sentinel_task, 5_000)

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed a connection — over-cap URL mock did not short-circuit"

    # Keep-alive verification: second request on the same socket.
    request2 =
      [
        "GET #{mock_path}?second=true HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    case :gen_tcp.send(sock, request2) do
      :ok ->
        response2 = BF.recv_response(sock, 5_000)
        :gen_tcp.close(sock)

        assert response2 =~ "200",
               "Second request on same socket did not succeed — keep-alive broken: #{inspect(response2)}"

        assert String.contains?(response2, mock_body),
               "Second response missing mock body — keep-alive broken: #{inspect(response2)}"

      {:error, reason} ->
        flunk(
          "Could not send second request — connection closed after over-cap mock: #{inspect(reason)}"
        )
    end

    skipped_event = await_skipped_telemetry(2_000)

    assert skipped_event != nil,
           "Expected exactly one [:alternera_proxy, :streaming, :body_inspection, :skipped] event"

    {_event, _measurements, metadata} = skipped_event

    assert metadata[:reason] == :over_cap,
           "Expected :skipped reason :over_cap, got #{inspect(metadata[:reason])}"
  end

  test "length over-cap with URL-only mock: mock fires, upstream untouched, keep-alive survives",
       %{api_key: api_key} do
    mock_path = "#{@mock_path_prefix}length-overcap-#{System.unique_integer([:positive])}"
    mock_body = ~s({"mock":"length-url-fired"})

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "URL-only mock for over-cap length #{mock_path}",
          priority: 2,
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path}
          },
          status_code: 200,
          response_text_body: mock_body,
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(300)

    {sentinel_port, sentinel_task} = start_sentinel_listener()

    body = build_large_json(@over_cap_size)

    request1 =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Content-Type: application/json\r\n",
        "Content-Length: #{byte_size(body)}\r\n",
        "\r\n",
        body
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request1)

    response1 = recv_one_response(sock, 15_000)

    assert response1 =~ "200", "Expected 200 from URL mock, got:\n#{response1}"

    assert String.contains?(response1, mock_body),
           "URL mock body missing from response 1:\n#{response1}"

    sentinel_result = Task.await(sentinel_task, 5_000)

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed a connection — over-cap URL mock did not short-circuit"

    request2 =
      [
        "GET #{mock_path}?second=true HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Connection: close\r\n",
        "\r\n"
      ]
      |> IO.iodata_to_binary()

    case :gen_tcp.send(sock, request2) do
      :ok ->
        response2 = BF.recv_response(sock, 5_000)
        :gen_tcp.close(sock)

        assert response2 =~ "200",
               "Second request on same socket did not succeed — keep-alive broken: #{inspect(response2)}"

        assert String.contains?(response2, mock_body),
               "Second response missing mock body — keep-alive broken: #{inspect(response2)}"

      {:error, reason} ->
        flunk(
          "Could not send second request — connection closed after over-cap mock: #{inspect(reason)}"
        )
    end

    skipped_event = await_skipped_telemetry(2_000)

    assert skipped_event != nil,
           "Expected exactly one [:alternera_proxy, :streaming, :body_inspection, :skipped] event"

    {_event, _measurements, metadata} = skipped_event

    assert metadata[:reason] == :over_cap,
           "Expected :skipped reason :over_cap, got #{inspect(metadata[:reason])}"
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

  defp start_sentinel_listener do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    parent = self()

    task =
      Task.async(fn ->
        case :gen_tcp.accept(listen, 5_000) do
          {:ok, sock} ->
            send(parent, :upstream_connected)
            :gen_tcp.close(sock)
            :gen_tcp.close(listen)
            :connected

          {:error, :timeout} ->
            :gen_tcp.close(listen)
            :no_connection
        end
      end)

    {port, task}
  end

  # A JSON body over the cap. The test verifies that the over-cap path does
  # not evaluate the body condition and lets the URL-only mock fire.
  defp build_large_json(target_size) do
    prefix = ~s({"action":"approve","data":")
    suffix = ~s("})
    filler_size = target_size - byte_size(prefix) - byte_size(suffix)
    filler = :binary.copy("a", max(filler_size, 0))
    prefix <> filler <> suffix
  end

  defp encode_chunked(body, opts) do
    chunk_size = Keyword.get(opts, :chunk_size, 8_192)
    encode_chunked_loop(body, chunk_size, [])
  end

  defp encode_chunked_loop(<<>>, _chunk_size, acc),
    do: IO.iodata_to_binary([acc, "0\r\n\r\n"])

  defp encode_chunked_loop(body, chunk_size, acc) do
    take = min(byte_size(body), chunk_size)
    <<chunk::binary-size(^take), rest::binary>> = body
    line = Integer.to_string(take, 16) <> "\r\n"
    encode_chunked_loop(rest, chunk_size, [acc, line, chunk, "\r\n"])
  end

  # Read exactly one HTTP/1.1 response (headers + Content-Length body)
  # off the socket, leaving any further bytes in the kernel buffer for
  # the next request to consume. Falls back to draining-until-close if
  # Content-Length is absent.
  defp recv_one_response(sock, timeout) do
    case recv_until_headers(sock, <<>>, timeout) do
      {:ok, head, rest} ->
        case content_length(head) do
          nil ->
            head <> rest <> drain_to_close(sock, timeout)

          n ->
            need = n - byte_size(rest)

            body =
              if need > 0 do
                case :gen_tcp.recv(sock, need, timeout) do
                  {:ok, more} -> rest <> more
                  _ -> rest
                end
              else
                rest
              end

            head <> body
        end

      {:error, _} ->
        <<>>
    end
  end

  defp recv_until_headers(sock, acc, timeout) do
    case :binary.match(acc, "\r\n\r\n") do
      {pos, 4} ->
        head = binary_part(acc, 0, pos + 4)
        rest = binary_part(acc, pos + 4, byte_size(acc) - pos - 4)
        {:ok, head, rest}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, timeout) do
          {:ok, more} -> recv_until_headers(sock, acc <> more, timeout)
          {:error, _} = err -> err
        end
    end
  end

  defp content_length(head) do
    head
    |> String.split("\r\n")
    |> Enum.find_value(fn line ->
      case String.split(line, ":", parts: 2) do
        [name, value] ->
          if String.downcase(String.trim(name)) == "content-length" do
            case Integer.parse(String.trim(value)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  defp drain_to_close(sock, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, more} -> more <> drain_to_close(sock, timeout)
      _ -> <<>>
    end
  end

  defp await_skipped_telemetry(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await_skipped(deadline)
  end

  defp do_await_skipped(deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    events = RemoteTelemetry.drain(min(remaining, 250))

    skipped =
      Enum.find(events, fn
        {[:alternera_proxy, :streaming, :body_inspection, :skipped], _, _} -> true
        _ -> false
      end)

    cond do
      skipped != nil -> skipped
      System.monotonic_time(:millisecond) >= deadline -> nil
      true -> do_await_skipped(deadline)
    end
  end

  defp create_mock(tenant_id, attrs, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    attrs_with_defaults =
      Map.merge(
        %{tenant_id: tenant_id, type: "mock", enabled: true, priority: 1, status_code: 200},
        attrs
      )

    body = Jason.encode!(%{data: %{type: "test", attributes: attrs_with_defaults}})

    case Req.post(url, body: body, headers: auth_headers(api_key)) do
      {:ok, %{status: status, body: response_body}} when status in [200, 201] ->
        {:ok, %{id: get_in(response_body, ["data", "id"])}}

      {:ok, %{status: status, body: body}} ->
        Logger.error("Failed to create mock: status=#{status}, body=#{inspect(body)}")
        {:error, body}

      {:error, error} ->
        Logger.error("Failed to create mock: #{inspect(error)}")
        {:error, error}
    end
  end

  defp delete_test(tenant_id, test_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests/#{test_id}"
    Req.delete(url, headers: auth_headers(api_key))
    :ok
  end

  defp cleanup_all_tests(tenant_id, api_key) do
    url = "#{@phoenix_base_url}/tenants/#{tenant_id}/tests"

    case Req.get(url, headers: auth_headers(api_key)) do
      {:ok, %{status: 200, body: %{"data" => tests}}} ->
        Enum.each(tests, fn %{"id" => id} -> delete_test(tenant_id, id, api_key) end)

      _ ->
        :ok
    end
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
