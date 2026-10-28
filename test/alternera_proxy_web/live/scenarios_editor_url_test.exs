defmodule AlterneraProxyWeb.ScenariosEditorUrlTest do
  @moduledoc """
  The scenario editor opens as a `patch` on TestsLive with `action=new` /
  `action=edit` in the query string, so those patches have to carry the rest of
  the query with them — `handle_params` re-reads the tab, filters and expansion
  from params on every pass. They also have to be cleared again on close, or the
  URL the close patches to re-opens the editor.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Scenario

  setup %{conn: conn} do
    # Scoped to this test process rather than the global app env, so the module
    # stays async.
    global = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(global, :scenarios_enabled, true)
    )

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp create_scenario(tenant) do
    Scenario
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Scenario #{System.unique_integer([:positive])}",
        steps: []
      },
      authorize?: false
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  test "opening the new-scenario editor keeps the rest of the query string", %{conn: conn} do
    {:ok, view, _html} =
      live(conn, "/tests?tests_tab=scenarios&tests_filters_collapsed=true")

    view |> element(~s(button[phx-click="new_scenario"]) <> ":first-of-type") |> render_click()

    path = assert_patch(view)

    assert path =~ "action=new", "the editor should open"

    assert path =~ "tests_filters_collapsed=true",
           "opening the editor should not drop the rest of the query string"
  end

  test "opening the edit-scenario editor keeps the rest of the query string", %{
    conn: conn,
    tenant: tenant
  } do
    scenario = create_scenario(tenant)

    {:ok, view, _html} =
      live(conn, "/tests?tests_tab=scenarios&tests_filters_collapsed=true")

    view
    |> element(~s([phx-click="edit_scenario"][phx-value-scenario-id="#{scenario.id}"]))
    |> render_click()

    path = assert_patch(view)

    assert path =~ "action=edit"
    assert path =~ "scenario_id=#{scenario.id}"

    assert path =~ "tests_filters_collapsed=true",
           "opening the editor should not drop the rest of the query string"
  end

  test "closing the editor clears the action so it does not re-open", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests?tests_tab=scenarios")

    view |> element(~s(button[phx-click="new_scenario"]) <> ":first-of-type") |> render_click()
    assert assert_patch(view) =~ "action=new"

    view |> element(~s(button[phx-click="close_editor"]), "Cancel") |> render_click()

    path = assert_patch(view)

    refute path =~ "action=",
           "closing should drop action= from the URL, or the patch re-opens the editor"

    refute path =~ "scenario_id="
  end

  # The editor shows the webhook token, which runs the scenario; it opened
  # for any member who put `action=edit` in the URL.
  test "a log viewer's edit URL does not open the editor", %{conn: conn, tenant: tenant} do
    scenario = create_scenario(tenant)
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    viewer =
      Ash.update!(viewer, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    {:ok, _view, html} =
      live(
        log_in_user(recycle(conn), viewer),
        "/tests?tests_tab=scenarios&action=edit&scenario_id=#{scenario.id}"
      )

    refute html =~ "/api/webhooks/scenarios/"
    refute html =~ ~s(phx-click="regenerate_webhook_token")
  end
end
