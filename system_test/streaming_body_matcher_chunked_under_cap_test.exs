Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingBodyMatcherChunkedUnderCapTest do
  @moduledoc """
  Chunked body matcher dispatch (under-cap full + over-cap
  prefix-then-stream).

  Tenant has a mock with a `request_body_json` matcher. The proxy:

    1. Pre-buffers the chunked body (forwarder prebuffer), capturing
       the chunk-encoded bytes verbatim and feeding decoded body bytes
       to the inspection buffer.
    2. Under-cap: hands the *decoded* view (via
       `InspectionBuffer.complete/1`) to the matcher engine — the
       byte-faithful body carries chunk framing matchers can't parse —
       and either fires the mock or forwards the byte-faithful body
       verbatim to upstream.
    3. Over-cap: skips body matchers (decoded view truncated) and runs
       `send_prefix_then_stream` so the captured prefix is sent + the
       rest of the body is streamed from inbound.

  Tests cover:
    - chunked JSON matches → mock fires; no upstream contact (#3)
    - chunked JSON does not match → upstream gets bytes (#4)
    - chunked JSON OVER cap → matchers skipped; upstream gets full
      body via prefix-then-stream (#6)
  """
  use ExUnit.Case, async: false
  require Logger

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @tenant_id BF.system_test_tenant_id()

  setup_all do
    {proxy_running, phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    unless phoenix_running, do: raise("Phoenix server must be running on port 4000")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)

    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: true,
        body_match_max_bytes: 65_536
      })

    on_exit(fn ->
      cleanup_all_tests(@tenant_id, api_key)
      # The tenant is shared with every other system test file.
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{body_matching_enabled: false})
    end)

    {:ok, api_key: api_key}
  end

  test "chunked JSON matching mock fires; no upstream contact", %{api_key: api_key} do
    mock_path = "/api/chunked-orders-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Chunked body matcher mock #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "42"
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"fired"}),
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    padding = String.duplicate("x", 30_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, sentinel_port} = :inet.port(listen)
    parent = self()

    sentinel_task =
      Task.async(fn ->
        case :gen_tcp.accept(listen, 3_000) do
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

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{sentinel_port}\r\n",
        "Content-Type: application/json\r\n",
        "Transfer-Encoding: chunked\r\n",
        "\r\n",
        encode_chunked(json_body, chunk_size: 8_192)
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    assert response =~ "200" and response =~ "mock",
           "Expected mock fire on chunked body match; got:\n#{response}"

    sentinel_result = Task.await(sentinel_task, 5_000)
    refute_receive :upstream_connected, 100

    assert sentinel_result == :no_connection,
           "Upstream sentinel observed connection — chunked body-matcher mock did not short-circuit"
  end

  test "chunked JSON NOT matching mock → forwarded to upstream with body intact", %{
    api_key: api_key
  } do
    mock_path = "/api/chunked-no-match-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Chunked body matcher mock that won't match #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "999"
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"should_not_fire"}),
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    padding = String.duplicate("y", 29_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    {upstream_port, server_task} = BF.start_capture_upstream(expect_close: true)

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: application/json\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n",
        "\r\n",
        encode_chunked(json_body, chunk_size: 8_192)
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    refute response =~ "should_not_fire",
           "Mock fired on non-matching chunked body: #{inspect(response)}"

    upstream_bytes = Task.await(server_task, 15_000)

    assert is_binary(upstream_bytes), "Upstream did not capture: #{inspect(upstream_bytes)}"

    # The proxy forwards the byte-faithful chunked body — upstream sees
    # the chunk-encoded form. Verify the JSON content survives by
    # decoding the chunked transfer.
    upstream_decoded = decode_chunked_body(upstream_bytes)

    assert String.contains?(upstream_decoded, json_body),
           """
           Decoded chunked body did not reach upstream after non-matching
           body matcher — pre-buffer must forward the captured chunked
           bytes when the matcher does not match.

           Sent #{byte_size(json_body)} bytes JSON; upstream got
           #{byte_size(upstream_decoded)} bytes decoded.
           """
  end

  test "chunked JSON OVER cap → matchers skipped; full body forwarded via prefix-then-stream", %{
    api_key: api_key
  } do
    mock_path = "/api/chunked-overcap-#{System.unique_integer([:positive])}"

    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Chunked body matcher mock for over-cap test #{mock_path}",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => mock_path},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.user.id",
              "expected_value" => "42"
            }
          },
          status_code: 200,
          response_text_body: ~s({"mock":"should_not_fire"}),
          response_headers: %{"content-type" => "application/json"}
        },
        api_key
      )

    on_exit(fn -> delete_test(@tenant_id, mock.id, api_key) end)
    Process.sleep(500)

    # 1.5 MB body — exceeds the default 1 MiB inspection cap. Body matcher
    # cannot run; the prefix-then-stream forward path must deliver the
    # full body to upstream byte-for-byte.
    padding = String.duplicate("z", 1_500_000)
    json_body = ~s({"user":{"id":42,"name":"alice"},"padding":"#{padding}"})

    {upstream_port, server_task} =
      BF.start_capture_upstream(expect_close: true, recv_timeout: 30_000)

    request =
      [
        "POST #{mock_path} HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "Content-Type: application/json\r\n",
        "Transfer-Encoding: chunked\r\n",
        "Connection: close\r\n",
        "\r\n",
        encode_chunked(json_body, chunk_size: 16_384)
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 15_000)
    :gen_tcp.close(sock)

    refute response =~ "should_not_fire",
           "Mock fired despite over-cap body (matcher must skip): #{inspect(response)}"

    upstream_bytes = Task.await(server_task, 30_000)
    assert is_binary(upstream_bytes), "Upstream did not capture: #{inspect(upstream_bytes)}"

    upstream_decoded = decode_chunked_body(upstream_bytes)

    assert byte_size(upstream_decoded) == byte_size(json_body),
           """
           Decoded upstream body size mismatch — prefix-then-stream
           dropped or duplicated bytes.

           Sent: #{byte_size(json_body)} bytes JSON
           Got:  #{byte_size(upstream_decoded)} bytes decoded
           """

    assert upstream_decoded == json_body,
           "Body bytes diverged from client send — prefix-then-stream did not preserve body"
  end

  # ------------------------------------------------------------------
  # Helpers
  # ------------------------------------------------------------------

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

  # Extract the decoded body from an upstream-captured request that
  # arrived chunk-encoded.
  defp decode_chunked_body(captured) do
    [_head, body] = :binary.split(captured, "\r\n\r\n")
    decode_chunked_loop(body, [])
  end

  defp decode_chunked_loop(buf, acc) do
    case :binary.split(buf, "\r\n") do
      [size_line, rest] ->
        case Integer.parse(size_line, 16) do
          {0, _} -> IO.iodata_to_binary(:lists.reverse(acc))
          {n, _} ->
            <<chunk::binary-size(^n), "\r\n", more::binary>> = rest
            decode_chunked_loop(more, [chunk | acc])
          :error ->
            IO.iodata_to_binary(:lists.reverse(acc))
        end
      _ ->
        IO.iodata_to_binary(:lists.reverse(acc))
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
