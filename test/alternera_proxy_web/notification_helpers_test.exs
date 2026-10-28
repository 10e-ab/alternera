defmodule AlterneraProxyWeb.NotificationHelpersTest do
  @moduledoc """
  `toast/3` shows a toast on the page it is pushed from and nothing else: no
  flash message (spec 061, Q5).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.NotificationHelpers
  alias Phoenix.LiveView.Socket
  alias Phoenix.LiveView.Utils

  test "toast/3 pushes the notification event and sets no flash" do
    socket = NotificationHelpers.toast(%Socket{}, :info, "Bo deleted 'orders'")

    assert [["notification", %{type: "info", message: "Bo deleted 'orders'"}]] =
             Utils.get_push_events(socket)

    assert Map.get(socket.assigns, :flash, %{}) == %{}
  end
end
