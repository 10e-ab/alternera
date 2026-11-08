defmodule AlterneraProxyWeb.TenantShow.ContextSwitchesSectionTest do
  @moduledoc """
  The on/off switches of the Assistant's Context and Recipes pages
  (`TenantShow.ContextSection`, `TenantShow.RecipesSection`): a tool, a
  page area, a guide topic and a recipe turn off and back on, the row says
  Off in words, the guide's core has no switch, a member who is not a
  tenant admin sees the switches disabled, and a shipped recipe offers
  Edit a copy.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.ContextSwitch
  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.TenantShow.ContextSection

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  setup %{conn: conn} do
    features(%{multi_user: true, multi_tenant: true, assistant: true})
    tenant = create_tenant()
    # Setting the current tenant makes the user its tenant admin.
    owner = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, owner), owner: owner, tenant: tenant}
  end

  defp open(conn, tenant, tab) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")
    view
  end

  # The rows as stored: the test's settings cache is its own instance,
  # which the view's writes do not drop, so the table is read.
  defp stored(tenant, owner) do
    {:ok, rows} = ContextSwitch.list(actor: owner, tenant: tenant.id)
    MapSet.new(rows, & &1.item)
  end

  test "an area, a topic and a tool turn off and back on", %{
    conn: conn,
    tenant: tenant,
    owner: owner
  } do
    view = open(conn, tenant, "assistant_context")

    # The guide's core has no switch; a topic has one.
    refute has_element?(view, "#context-switch-guide-core")
    assert has_element?(view, ~s(#context-switch-guide-conditions[aria-checked="true"]))

    for {switch, item} <- [
          {"#context-switch-area-traffic", "area:traffic"},
          {"#context-switch-guide-conditions", "guide:conditions"}
        ] do
      view |> element(switch) |> render_click()
      assert has_element?(view, ~s(#{switch}[aria-checked="false"]))
      assert MapSet.member?(stored(tenant, owner), item)
    end

    assert has_element?(view, ~s(#context-part-area-traffic[data-enabled="false"]))
    assert has_element?(view, "#context-part-off-area-traffic", "Off")
    assert has_element?(view, "#context-part-off-guide-conditions", "Off")

    # A tool, in the Tools table, which stays open after the switch.
    view |> element("#context-tools-toggle") |> render_click()
    view |> element("#context-switch-tool-list_variables") |> render_click()
    assert has_element?(view, "#context-tools-table #context-part-off-tool-list_variables")
    assert MapSet.member?(stored(tenant, owner), "tool:list_variables")

    # Back on.
    view |> element("#context-switch-area-traffic") |> render_click()
    assert has_element?(view, ~s(#context-switch-area-traffic[aria-checked="true"]))
    refute MapSet.member?(stored(tenant, owner), "area:traffic")
    refute has_element?(view, "#context-part-off-area-traffic")
  end

  test "a member who is not a tenant admin sees the switches disabled", %{
    owner: owner,
    tenant: tenant
  } do
    {:ok, _} = ContextOverrides.disable(tenant.id, "guide:conditions", owner)
    viewer = create_user(%{})
    create_membership(viewer, tenant, "log_viewer")

    document =
      render_component(ContextSection,
        id: "tenant-context-section",
        tenant: tenant,
        current_user: viewer,
        is_tenant_admin: false
      )
      |> LazyHTML.from_fragment()

    refute Enum.empty?(
             LazyHTML.query(document, ~s(#context-switch-guide-conditions[aria-checked="false"]))
           )

    refute Enum.empty?(LazyHTML.query(document, "#context-switch-guide-conditions[disabled]"))
    refute Enum.empty?(LazyHTML.query(document, "#context-switch-area-traffic[disabled]"))
  end

  test "a recipe turns off and back on; a shipped one offers Edit a copy", %{
    conn: conn,
    tenant: tenant,
    owner: owner
  } do
    view = open(conn, tenant, "assistant_recipes")
    row = "#recipe-shipped-send_requests_to_another_host"

    assert has_element?(view, "#{row}-copy", "Edit a copy")
    assert has_element?(view, ~s(#{row}-switch[aria-checked="true"]))

    view |> element("#{row}-switch") |> render_click()
    assert has_element?(view, ~s(#{row}-switch[aria-checked="false"]))
    assert has_element?(view, "#{row}-off", "Off")
    assert MapSet.member?(stored(tenant, owner), "recipe:send_requests_to_another_host")

    view |> element("#{row}-switch") |> render_click()
    assert has_element?(view, ~s(#{row}-switch[aria-checked="true"]))
    refute MapSet.member?(stored(tenant, owner), "recipe:send_requests_to_another_host")
  end
end
