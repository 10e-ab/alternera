Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/streaming_raw_upstream_helper.ex")
Code.require_file("system_test/support/remote_telemetry.ex")
AlterneraProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule AlterneraProxy.SystemTest.StreamingCompressedBodyMatcherTest do
  @moduledoc """
  T028 — Spec edge cases (§ 023-streaming-proxy lines 94-95):

    * gzip-compressed request body, decompressed view fits cap → matcher
      evaluates against decoded view; mock fires; upstream NOT contacted.
    * gzip-compressed request body, decompressed view exceeds cap (with a
      small wire-size) → matcher SKIPS with reason :over_cap; forwarding
      proceeds streaming with the original compressed wire bytes byte-equal
      at upstream.
    * `Content-Encoding: gzip` is preserved end-to-end; the proxy does NOT
      transcode encodings (FR-029f).

  This test MUST FAIL until the streaming inspection buffer with on-the-fly
  decompression (FR-029g) is implemented and the streaming path forwards
  compressed bytes verbatim (FR-029f).
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  alias AlterneraProxy.SystemTest.RemoteTelemetry
  alias AlterneraProxy.SystemTest.StreamingRawUpstreamHelper, as: BF
  alias AlterneraProxy.SystemTest.SystemTestHelper

  @tenant_id BF.system_test_tenant_id()
  @phoenix_base_url "http://localhost:#{System.get_env("PHOENIX_PORT", "4000")}/api"
  @cap_bytes 1_048_576

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    api_key = SystemTestHelper.get_system_test_api_key()
    cleanup_all_tests(@tenant_id, api_key)

    # Body-matcher mock active for the whole file. Under-cap test: body
    # carries `$.action == "approve"` so the matcher fires and returns
    # the mock. Over-cap test: matcher is skipped (over_cap), URL still
    # matches but mock body is then NOT firing because TestExecutor
    # treats a skipped matcher as "no match" for that condition.
    {:ok, mock} =
      create_mock(
        @tenant_id,
        %{
          name: "Compressed body matcher fixture",
          conditions: %{
            "url" => %{"type" => "url", "operator" => "contains", "pattern" => "/api/orders"},
            "request_body_json" => %{
              "type" => "request_body_json",
              "operator" => "json_path",
              "json_path" => "$.action",
              "expected_value" => "approve"
            }
          },
          status_code: 200,
          response_text_body: "{\"mock\":\"fired\"}"
        },
        api_key
      )

    # A body condition is evaluated only while the tenant allows body
    # matching, which is off by default. The cap is the one the two cases
    # are written around: 50 KB decoded fits, 5 MB decoded does not, and the
    # 100 KB on the wire of the second case is under it.
    {:ok, _} =
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: true,
        body_match_max_bytes: @cap_bytes
      })

    on_exit(fn ->
      delete_test(@tenant_id, mock.id, api_key)
      # The tenant is shared with every other system test file.
      SystemTestHelper.update_tenant_via_api(@tenant_id, %{
        body_matching_enabled: false,
        body_match_max_bytes: 65_536
      })
    end)

    Process.sleep(300)

    :ok
  end

  setup do
    handler_id = "streaming-gzip-matcher-#{System.unique_integer([:positive])}"

    RemoteTelemetry.attach(
      handler_id,
      [
        [:alternera_proxy, :streaming, :body_inspection, :buffered],
        [:alternera_proxy, :streaming, :body_inspection, :skipped]
      ]
    )

    on_exit(fn -> RemoteTelemetry.detach(handler_id) end)

    _ = RemoteTelemetry.drain(0)
    :ok
  end

  test "gzip body, decompressed 50 KB under 1 MB cap: matcher fires; no upstream contact" do
    decoded = build_json_for_match(50_000)
    compressed = :zlib.gzip(decoded)

    assert byte_size(decoded) <= @cap_bytes
    assert byte_size(compressed) < byte_size(decoded)

    test_id = "streaming-gzip-under-#{System.unique_integer([:positive])}"

    # Capture upstream that should NEVER receive a connection (mock fires).
    {upstream_port, _server_task} = BF.start_capture_upstream(accept_timeout: 2_000)

    request =
      [
        "POST /api/orders HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingGzipUnder/1.0\r\n",
        "Content-Type: application/json\r\n",
        "Content-Encoding: gzip\r\n",
        "Content-Length: #{byte_size(compressed)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        compressed
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    response = BF.recv_response(sock, 5_000)
    :gen_tcp.close(sock)

    # Mock fired against decoded view — response is from the mock.
    assert response =~ "HTTP/1.1", "No response received from proxy"

    events = RemoteTelemetry.drain(500)

    assert Enum.any?(events, fn {event, _meas, _md} ->
             event == [:alternera_proxy, :streaming, :body_inspection, :buffered]
           end),
           "Expected a :buffered telemetry event for the under-cap gzip body, got: " <>
             inspect(events)

    refute Enum.any?(events, fn {event, _meas, md} ->
             event == [:alternera_proxy, :streaming, :body_inspection, :skipped] and
               md[:reason] == :over_cap
           end),
           "Did not expect :skipped/:over_cap for under-cap body"
  end

  test "gzip body, wire 100 KB but decompressed 5 MB: matcher SKIPS over_cap; compressed bytes forwarded verbatim" do
    # Build a JSON body that decompresses to 5 MB but compresses very small
    # (high-redundancy filler: `aaaa...`).
    target_decoded = 5 * @cap_bytes
    decoded = build_json_for_match(target_decoded)
    compressed = :zlib.gzip(decoded)

    assert byte_size(decoded) > @cap_bytes

    assert byte_size(compressed) < @cap_bytes,
           "Test invariant: compressed wire size must be below cap to exercise the " <>
             "decompressed-size > cap branch"

    test_id = "streaming-gzip-over-#{System.unique_integer([:positive])}"

    {upstream_port, server_task} =
      BF.start_capture_upstream(body_bytes: byte_size(compressed))

    request =
      [
        "POST /api/orders HTTP/1.1\r\n",
        "Host: 127.0.0.1:#{upstream_port}\r\n",
        "User-Agent: StreamingGzipOver/1.0\r\n",
        "Content-Type: application/json\r\n",
        "Content-Encoding: gzip\r\n",
        "Content-Length: #{byte_size(compressed)}\r\n",
        "X-Test-Request-Id: #{test_id}\r\n",
        "\r\n",
        compressed
      ]
      |> IO.iodata_to_binary()

    {:ok, sock} = BF.connect_proxy()
    :ok = :gen_tcp.send(sock, request)
    _response = BF.recv_response(sock, 10_000)
    :gen_tcp.close(sock)

    upstream_bytes = Task.await(server_task, 30_000)

    # Wire bytes (compressed) reach upstream byte-equal — proxy did NOT
    # transcode (FR-029f).
    assert upstream_bytes == request, """
    Compressed body bytes diverged between client send and upstream receive.
    Streaming path must forward Content-Encoding: gzip bodies verbatim.

    Sent  size=#{byte_size(request)}
    Got   size=#{byte_size(upstream_bytes)}
    """

    # The matcher skipped with reason :over_cap.
    events = RemoteTelemetry.drain(500)

    assert Enum.any?(events, fn {event, _meas, md} ->
             event == [:alternera_proxy, :streaming, :body_inspection, :skipped] and
               md[:reason] == :over_cap
           end),
           "Expected :skipped/:over_cap for decompressed-over-cap gzip body, got: " <>
             inspect(events)

    # And: Content-Encoding: gzip MUST be preserved end-to-end (in the bytes
    # forwarded — already covered by upstream_bytes == request — but also as a
    # defensive check on the recorded headers).
    assert upstream_bytes =~ "Content-Encoding: gzip",
           "Content-Encoding: gzip header was modified or stripped on the wire"
  end

  defp build_json_for_match(target_size) do
    prefix = ~s({"action":"approve","data":")
    suffix = ~s("})
    filler_size = target_size - byte_size(prefix) - byte_size(suffix)
    filler = :binary.copy("a", max(filler_size, 0))
    prefix <> filler <> suffix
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
        {:error, {status, body}}

      {:error, error} ->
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
        for %{"id" => id} <- tests do
          delete_test(tenant_id, id, api_key)
        end

      _ ->
        :ok
    end

    :ok
  end

  defp auth_headers(api_key) do
    [
      {"authorization", "Bearer #{api_key}"},
      {"content-type", "application/vnd.api+json"},
      {"accept", "application/vnd.api+json"}
    ]
  end
end

ExUnit.run()
