defmodule ReactiveProxyWeb.RoutingRulesLive.CompileButtonTest do
  # Now uses test instance isolation - can run async
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.RoutingRuleFactory

  describe "routing rules compile button functionality" do
    setup %{conn: conn} do
      # Create test tenant and admin user
      tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

      admin_user =
        create_user(%{
          email: "admin_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id,
          role: :tenant_admin
        })

      # Create a few test routing rules
      rule1 =
        insert_routing_rule(%{
          tenant_id: tenant.id,
          name: "Test Rule 1",
          host_pattern: "api.example.com",
          enabled: true,
          priority: 10,
          conditions: [
            %{"type" => "method", "value" => "GET"}
          ]
        })

      rule2 =
        insert_routing_rule(%{
          tenant_id: tenant.id,
          name: "Test Rule 2",
          host_pattern: "*.staging.com",
          enabled: true,
          priority: 20,
          conditions: [
            %{"type" => "path", "pattern" => "/api/*", "match_type" => "glob"}
          ]
        })

      conn = log_in_user(conn, admin_user)

      {:ok, conn: conn, tenant: tenant, admin_user: admin_user, rule1: rule1, rule2: rule2}
    end

    test "displays compile button for users", %{conn: conn} do
      {:ok, view, html} = live(conn, "/routing-rules")

      # Should display the compile button (shown to all users, permission checked on click)
      assert has_element?(view, "#compile-rules-button")
      assert html =~ "Compile Rules"
      # Button opens modal first, then compile_rules is in the modal
      assert html =~ "phx-click=\"show_compile_modal\""
    end

    test "compile button is enabled when rules exist", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Button should be enabled when rules exist
      _compile_button = element(view, "#compile-rules-button")
      refute has_element?(view, "#compile-rules-button[disabled]")
      assert has_element?(view, "#compile-rules-button:not([disabled])")
    end

    test "compile button is disabled when no enabled rules exist", %{
      conn: conn,
      rule1: rule1,
      rule2: rule2,
      tenant: tenant
    } do
      # Disable all rules
      rule1
      |> Ash.Changeset.for_update(:update, %{enabled: false},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      rule2
      |> Ash.Changeset.for_update(:update, %{enabled: false},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/routing-rules")

      # Button should be disabled when no enabled rules exist
      assert has_element?(view, "#compile-rules-button[disabled]")
    end

    test "clicking compile button opens compile modal", %{conn: conn} do
      {:ok, view, html} = live(conn, "/routing-rules")
      refute html =~ "Compilation Options"

      view
      |> element("#compile-rules-button")
      |> render_click()

      assert render(view) =~ "Compilation Options"
    end
  end
end
