defmodule AlterneraProxy.Proxy.Streaming.RecordingFirstByteTest do
  @moduledoc """
  `Recording.capture_response_headers/2` stamps `first_byte_mono` the FIRST
  time it runs — that is the time-to-first-byte anchor emitted as
  `first_byte_response_time_us`. Trailers and re-entry route through the same
  function, so the stamp must be first-write-wins or a late trailing-HEADERS
  block would silently rewrite TTFB to the end of the response.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.Recording

  test "first capture_response_headers call stamps first_byte_mono" do
    acc = Recording.start_stream()
    assert acc.first_byte_mono == nil

    before = System.monotonic_time(:microsecond)
    acc = Recording.capture_response_headers(acc, [{":status", "200"}])
    after_ = System.monotonic_time(:microsecond)

    assert is_integer(acc.first_byte_mono)
    assert acc.first_byte_mono >= before
    assert acc.first_byte_mono <= after_
  end

  test "later calls do not move the stamp" do
    acc =
      Recording.start_stream()
      |> Recording.capture_response_headers([{":status", "200"}])

    stamp = acc.first_byte_mono

    # Re-entry with more headers (e.g. a trailing HEADERS block routed
    # through the same capture) must not overwrite the first stamp.
    acc = Recording.capture_response_headers(acc, [{"x-trailer", "1"}])

    assert acc.first_byte_mono == stamp
  end

  test "TTFB is measured against the (possibly backdated) started_mono" do
    backdated = System.monotonic_time(:microsecond) - 150_000

    acc =
      Recording.start_stream(started_mono: backdated)
      |> Recording.capture_response_headers([{":status", "200"}])

    ttfb = acc.first_byte_mono - acc.started_mono
    assert ttfb >= 150_000
  end
end
