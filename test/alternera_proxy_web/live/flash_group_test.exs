defmodule AlterneraProxyWeb.FlashGroupTest do
  @moduledoc """
  A message put with `put_flash` before a redirect reaches the next page
  only as its flash. `Layouts.flash_group/1` writes it there as data, which
  the Notification hook (assets/js/app.js) shows as a toast when the page
  mounts and then clears; before, the group rendered nothing and every such
  message was lost.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    {:ok, conn: log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))}
  end

  test "a redirect's message is on the next page for the toast", %{conn: conn} do
    {:ok, view, _html} =
      conn
      |> live(~p"/pipelines/#{Ash.UUID.generate()}/flow")
      |> follow_redirect(conn, ~p"/pipelines")

    assert has_element?(
             view,
             ~s(#flash-group [data-flash-kind="error"][data-flash-message="Pipeline not found"])
           )
  end

  test "a page arrived at without a message carries none", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines")
    refute has_element?(view, "#flash-group [data-flash-kind]")
  end
end
