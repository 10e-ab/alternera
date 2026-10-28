defmodule AlterneraProxyWeb.TestsEditorBodyMatchingOnTest do
  @moduledoc """
  The mounted editor of a tenant that allows body matching shows the cost
  note with the tenant's own cap.
  """

  # async: false — the editor reads the setting from the application-wide
  # settings cache. An async test gets a cache instance of its own, which the
  # LiveView process does not see.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Body On Tenant #{System.unique_integer([:positive])}"})

    tenant =
      update_tenant_and_sync(tenant, %{body_matching_enabled: true, body_match_max_bytes: 131_072})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  test "shows the cost note and the tenant's cap", %{conn: conn, tenant: tenant} do
    mock =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          conditions: %{
            "0" => %{"type" => "method", "value" => "POST", "enabled" => true},
            "1" => %{
              "type" => "request_body",
              "operator" => "contains",
              "value" => "order",
              "enabled" => true
            }
          }
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    # The cache entry is what the editor reads; write it last, after every
    # other write of the setup.
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, view, _html} = live(conn, "/tests/#{mock.id}/edit")

    note = view |> element("#body-matching-cost-note") |> render()
    assert note =~ "131,072 bytes"
    refute has_element?(view, "#body-matching-off-note")
  end
end
