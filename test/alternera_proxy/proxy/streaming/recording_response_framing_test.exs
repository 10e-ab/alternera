defmodule AlterneraProxy.Proxy.Streaming.RecordingResponseFramingTest do
  @moduledoc """
  The recorded response headers carry what the door wrote on the wire:
  `put_response_sent_headers/2` drops whatever the head declared under
  the names a door owns when it builds a head itself (content-length,
  transfer-encoding, connection) and puts the framing and `Connection` a
  mock, an answer or a re-framed body went out with; and
  `replace_response_content_length/2` updates a declared length to the
  one sent (HTTP/2, where no length is added to a head without one).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.Recording
  alias AlterneraProxy.Proxy.Streaming.Recording.Accumulator

  defp acc(headers), do: %Accumulator{response_headers: headers}

  test "put_response_sent_headers/2 drops the declared owned headers and puts the ones sent" do
    acc =
      acc([
        {":status", "200"},
        {"content-type", "text/plain"},
        {"Content-Length", "100"},
        {"connection", "keep-alive"}
      ])

    sent = [{"Connection", "close"}, {"Transfer-Encoding", "chunked"}]

    assert Recording.put_response_sent_headers(acc, sent).response_headers ==
             [{":status", "200"}, {"content-type", "text/plain"} | sent]

    # A declared length goes even when the head sent carries no length.
    assert Recording.put_response_sent_headers(acc, [{"Connection", "close"}]).response_headers ==
             [{":status", "200"}, {"content-type", "text/plain"}, {"Connection", "close"}]
  end

  test "put_response_sent_headers/2 adds what a head declared none of" do
    acc = acc([{":status", "204"}])

    assert Recording.put_response_sent_headers(acc, [{"content-length", "0"}]).response_headers ==
             [{":status", "204"}, {"content-length", "0"}]
  end

  test "replace_response_content_length/2 updates a declared length, keeping its name" do
    acc = acc([{":status", "200"}, {"Content-Length", "100"}, {"x", "y"}])

    assert Recording.replace_response_content_length(acc, 7).response_headers ==
             [{":status", "200"}, {"Content-Length", "7"}, {"x", "y"}]

    # No length declared: nothing was sent for it on HTTP/2, so none is added.
    none = acc([{":status", "200"}, {"x", "y"}])

    assert Recording.replace_response_content_length(none, 7).response_headers ==
             none.response_headers
  end
end
