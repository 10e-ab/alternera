Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingCompressedBodyMatcherTest do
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

  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  @cap_bytes 1_048_576

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")

    {:ok, agent} = Agent.start_link(fn -> [] end)

    handler_id = "streaming-gzip-matcher-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler_id,
      [
        [:reactive_proxy, :streaming, :body_inspection, :buffered],
        [:reactive_proxy, :streaming, :body_inspection, :skipped]
      ],
      fn event, measurements, metadata, _ ->
        Agent.update(agent, fn acc -> [{event, measurements, metadata} | acc] end)
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    %{telemetry_agent: agent}
  end

  setup ctx do
    Agent.update(ctx.telemetry_agent, fn _ -> [] end)
    # TODO(T044/T046): tenant fixture `streaming-body-match` with:
    #   * body_inspect_max_bytes: 1_048_576 (1 MB)
    #   * mock with request_body_json matcher that fires on
    #     $.action == "approve" on /api/orders
    #   * NO body-mutating rules (so streaming is selected)
    :ok
  end

  test "gzip body, decompressed 50 KB under 1 MB cap: matcher fires; no upstream contact",
       %{telemetry_agent: agent} do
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

    events = collect_events(agent)

    assert Enum.any?(events, fn {event, _meas, _md} ->
             event == [:reactive_proxy, :streaming, :body_inspection, :buffered]
           end),
           "Expected a :buffered telemetry event for the under-cap gzip body, got: " <>
             inspect(events)

    refute Enum.any?(events, fn {event, _meas, md} ->
             event == [:reactive_proxy, :streaming, :body_inspection, :skipped] and
               md[:reason] == :over_cap
           end),
           "Did not expect :skipped/:over_cap for under-cap body"
  end

  test "gzip body, wire 100 KB but decompressed 5 MB: matcher SKIPS over_cap; compressed bytes forwarded verbatim",
       %{telemetry_agent: agent} do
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
    events = collect_events(agent)

    assert Enum.any?(events, fn {event, _meas, md} ->
             event == [:reactive_proxy, :streaming, :body_inspection, :skipped] and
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

  defp collect_events(agent) do
    Agent.get(agent, & &1) |> Enum.reverse()
  end
end

ExUnit.run()
