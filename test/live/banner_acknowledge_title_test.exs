defmodule AlterneraProxyWeb.BannerAcknowledgeTitleTest do
  @moduledoc """
  The banner's X was titled "Dismiss notification" but acknowledges the row
  for every user. The tooltip now says what it does.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Notification

  test "the banner button is an acknowledge", %{conn: conn} do
    tenant = create_tenant()
    member = create_user(%{current_tenant_id: tenant.id})

    Notification
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      category: :security,
      severity: :warning,
      title: "Banner title test",
      message: "One pending row.",
      reference_id: "banner_title_test"
    })
    |> Ash.create!(actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

    {:ok, view, _html} = live(log_in_user(conn, member), "/monitor")

    assert has_element?(
             view,
             "[data-persistent-notification] button[phx-click='acknowledge_notification'][title='Acknowledge notification']"
           )

    refute render(view) =~ "Dismiss notification"
  end
end
