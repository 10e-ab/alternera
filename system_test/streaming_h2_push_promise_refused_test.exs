Code.require_file("system_test/support/system_test_bootstrap.ex")
Code.require_file("system_test/support/byte_faithful_helper.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingH2PushPromiseRefusedTest do
  @moduledoc """
  T024 — Acceptance Scenario 9 (spec § 023-streaming-proxy, FR-011).

  Given an upstream sends a `PUSH_PROMISE` frame on an HTTP/2 connection,
  when the proxy receives it, then the proxy refuses the promise with
  `RST_STREAM(REFUSED_STREAM)`. The promised stream is not bridged to the
  client. The originating request stream is unaffected.

  This test MUST FAIL until the streaming H2 codec implements PUSH_PROMISE
  refusal (T038/T041). Today neither path implements PUSH_PROMISE bridging
  so push doesn't reach the client at all, but the streaming spec requires
  the *explicit refusal* with REFUSED_STREAM and an unaffected origin
  stream — that is the property under test here.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :streaming

  alias ReactiveProxy.SystemTest.ByteFaithfulHelper, as: BF
  alias ReactiveProxy.SystemTest.SystemTestHelper

  setup_all do
    {proxy_running, _phoenix_running} = SystemTestHelper.verify_services_running()
    unless proxy_running, do: raise("Proxy server must be running on port 8888")
    :ok
  end

  test "upstream PUSH_PROMISE is refused with RST_STREAM(REFUSED_STREAM); original stream completes" do
    # TODO(T038/T041): implement a synthetic H2 upstream that:
    #   1. Accepts an h2 connection (over CONNECT-MITM TLS or h2c prior-knowledge)
    #   2. Receives a HEADERS frame for stream 1 (GET /push)
    #   3. Sends a HEADERS response for stream 1
    #   4. Sends a PUSH_PROMISE for promised stream 2 referencing stream 1
    #   5. Records all frames received from the proxy on the upstream side
    #
    # The expected proxy behavior:
    #   * Send RST_STREAM(REFUSED_STREAM, error_code=0x07) for promised stream 2
    #   * Do NOT bridge the promised stream to the client
    #   * Stream 1 continues normally (DATA, then trailers/end-stream)
    #   * No client-visible promise: client sees only stream 1 response
    #
    # Building a raw H2 upstream that injects a PUSH_PROMISE frame requires:
    #   * Encoding HPACK-compressed promised request headers
    #   * Choosing an even-numbered server-initiated stream id
    #   * Coordinating with the proxy's frame ordering rules (PUSH_PROMISE must
    #     precede any DATA on the associated stream)
    #
    # For the moment we leave the test as a flunk so it fails clearly during
    # TDD Phase 3.2, with the exact frame-shape requirements above documented.
    flunk(
      "Awaiting T038/T041 (PUSH_PROMISE refusal in streaming H2 codec). " <>
        "Test should: drive a synthetic H2 upstream that emits PUSH_PROMISE " <>
        "for stream 2 referencing stream 1; assert proxy-to-upstream frames " <>
        "include RST_STREAM(REFUSED_STREAM=0x07) for stream 2; assert client " <>
        "side never sees pushed resource; assert stream 1 completes 200 OK."
    )
  end

  test "originating request stream completes normally despite refused PUSH_PROMISE" do
    # TODO(T038/T041): same synthetic H2 upstream as above. Assert:
    #   * Client receives a complete 200 OK response on the originating GET stream
    #   * No protocol error / GOAWAY on the inbound connection
    #   * Subsequent requests on the same connection succeed
    flunk(
      "Awaiting T038/T041. Test should: open H2 over CONNECT-MITM, send " <>
        "GET /push, receive PUSH_PROMISE from upstream (which proxy refuses), " <>
        "then assert client's GET completes 200 with full body, and a follow-up " <>
        "GET /healthz on the same connection also succeeds."
    )
  end

  test "telemetry: refused-push event emitted; promised stream marked refused in telemetry metadata" do
    # TODO(T038/T041): attach handler for whichever event the codec emits on
    # PUSH_PROMISE refusal. Likely shape (final name to be locked when codec
    # is implemented):
    #   [:reactive_proxy, :streaming, :h2, :push_promise, :refused]
    # with metadata: %{
    #   inbound_stream_id: 1,
    #   promised_stream_id: <even integer>,
    #   error_code: 0x07
    # }
    flunk(
      "Awaiting T038/T041 telemetry. Test should: attach :telemetry handler " <>
        "for [:reactive_proxy, :streaming, :h2, :push_promise, :refused], drive " <>
        "the same synthetic H2 upstream as the previous tests, assert exactly one " <>
        "event fires for the promised stream id, and assert error_code is " <>
        "REFUSED_STREAM (0x07)."
    )
  end
end

ExUnit.run()
