defmodule AlterneraWeb.Security.LiveSocketFrameSizeTest do
  @moduledoc """
  The LiveView socket accepts any connection and JSON-decodes its frames
  before a channel join checks the session, so its frame size is bounded
  below WebSockAdapter's 10 MB default.
  """
  use ExUnit.Case, async: true

  test "the /live websocket has a max_frame_size of at most 4 MB" do
    {_path, Phoenix.LiveView.Socket, opts} =
      Enum.find(AlterneraWeb.Endpoint.__sockets__(), fn {path, _, _} -> path == "/live" end)

    frame_size = opts[:websocket][:max_frame_size]
    assert is_integer(frame_size)
    assert frame_size <= 4_000_000
  end
end
