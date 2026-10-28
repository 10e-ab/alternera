defmodule AlterneraProxyWeb.TenantShow.VariablesKeyPatternTest do
  @moduledoc """
  The variable Key input's browser check accepted lowercase and refused a
  leading digit, while the server (and the `{{KEY}}` substitution regex)
  accept exactly `[A-Z0-9_]+`. The two now agree, and the browser's own
  tooltip names the rule.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  test "the Key input's pattern matches the server rule", %{conn: conn} do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "var-pattern-admin-#{unique_id}@test.com",
        name: "Var Pattern Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=variables")

    view
    |> element("button[phx-click='show_create_variable_modal']", "New Variable")
    |> render_click()

    input = view |> element("#variable-form input[name='variable_form[key]']") |> render()
    assert input =~ ~s(pattern="[A-Z0-9_]+")
    assert input =~ ~s(title="Uppercase letters, digits and underscores")
  end
end
