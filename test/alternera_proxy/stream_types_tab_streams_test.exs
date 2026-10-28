defmodule AlterneraProxy.StreamTypesTabStreamsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.StreamTypes

  # StreamBuffer only delivers a subscriber's active streams, and the monitor
  # activates exactly what this returns for the open tab. A tab mapped to the
  # wrong stream does not fail anywhere: it just never updates live.
  test "each monitor tab activates the stream its rows come from" do
    assert StreamTypes.base_streams_for_tab("http") == [:http_exchanges, :rate_limit_stats]
    assert StreamTypes.base_streams_for_tab("websocket") == [:websocket_sessions]
    assert StreamTypes.base_streams_for_tab("websocket_messages") == [:websocket_messages]
    assert StreamTypes.base_streams_for_tab("ssl_errors") == [:certificate_errors]
    assert StreamTypes.base_streams_for_tab("passthrough") == [:passthrough_stats]
    assert StreamTypes.base_streams_for_tab("metrics") == [:metrics_snapshots, :pool_stats]

    assert StreamTypes.base_streams_for_tab("connections") == [
             :inbound_connections,
             :outbound_connections
           ]
  end
end
