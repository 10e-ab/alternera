defmodule AlterneraProxy.Proxy.Streaming.RecordingArrivalAnchorTest do
  @moduledoc """
  `Recording.start_stream/1` stamps `started_at`/`started_mono` at call time
  unless the codec hands over when the request actually arrived. Everything the
  proxy does before that call — pipeline evaluation, spy dispatch, a mock's
  configured delay, acquiring an upstream connection — then falls outside
  `response_time_us`, and `requested_at` claims the request arrived later than
  it did.

  The anchor was first wired up for the mock paths, which made the omission
  louder rather than quieter: an H2 mock reported client-perceived latency
  while ordinary H2 traffic on the same connection reported only the tail, so
  the two were no longer comparable.

  Every recording start in the streaming codecs must therefore pass the anchor.
  These values are per-request and cannot be recovered after the fact, so a new
  call site that forgets them loses the measurement silently — hence a test
  over the call sites themselves rather than one exchange shape.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.Recording

  @codecs [
    "lib/alternera_proxy/proxy/streaming/h1_pool_forwarder.ex",
    "lib/alternera_proxy/proxy/streaming/h2_holder_codec.ex"
  ]

  # The argument list of each `Recording.start_stream(` call, by balancing
  # parens from the opening one.
  defp start_stream_calls(source) do
    source
    |> String.split("Recording.start_stream(")
    |> tl()
    |> Enum.map(&balanced_args/1)
  end

  defp balanced_args(rest) do
    {args, _depth} =
      rest
      |> String.graphemes()
      |> Enum.reduce_while({"", 1}, fn
        _char, {acc, 0} -> {:halt, {acc, 0}}
        "(", {acc, depth} -> {:cont, {acc <> "(", depth + 1}}
        ")", {acc, 1} -> {:halt, {acc, 0}}
        ")", {acc, depth} -> {:cont, {acc <> ")", depth - 1}}
        char, {acc, depth} -> {:cont, {acc <> char, depth}}
      end)

    args
  end

  test "every streaming recording start passes the arrival anchor" do
    for path <- @codecs do
      calls = path |> File.read!() |> start_stream_calls()

      assert calls != [], "expected #{path} to start recordings"

      for {args, index} <- Enum.with_index(calls) do
        assert args =~ "started_at:" and args =~ "started_mono:",
               "Recording.start_stream call ##{index} in #{path} does not anchor the " <>
                 "exchange to when the request arrived:\n#{args}"
      end
    end
  end

  test "a nil anchor still falls back to call time" do
    acc = Recording.start_stream(started_at: nil, started_mono: nil)

    assert %DateTime{} = acc.started_at
    assert is_integer(acc.started_mono)
  end

  test "a supplied anchor is used verbatim" do
    at = DateTime.add(DateTime.utc_now(), -5, :second)
    mono = System.monotonic_time(:microsecond) - 5_000_000

    acc = Recording.start_stream(started_at: at, started_mono: mono)

    assert acc.started_at == at
    assert acc.started_mono == mono
  end
end
