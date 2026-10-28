defmodule AlterneraProxyWeb.Components.ActionsDropdownCreateMockTest do
  @moduledoc """
  The exchange Actions menu offers Create Mock only for an exchange whose
  recorded status a mock can serve (`TestFromExchange.mockable_status?/1`).
  A WebSocket handshake's 101 is interim: the editor would refuse the mock,
  so the item is not offered. Create Spy stays.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  defp menu(status_code) do
    render_component(&HttpExchangeComponents.actions_dropdown/1,
      exchange: %{
        id: "01a096b7-3bc8-7752-b583-ba88cf0963cd",
        url: "https://ws.example.com/socket",
        method: "GET",
        status_code: status_code
      },
      id_prefix: "detail",
      target: nil,
      can_create_test: true
    )
  end

  defp offers?(html, event) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(button[phx-click="#{event}"]))
    |> Enum.any?()
  end

  test "a final status offers Create Mock and Create Spy" do
    html = menu(200)
    assert offers?(html, "create_mock")
    assert offers?(html, "create_assertion")
  end

  test "a 101 handshake offers Create Spy but not Create Mock" do
    html = menu(101)
    refute offers?(html, "create_mock")
    assert offers?(html, "create_assertion")
  end
end
