defmodule ReactiveProxyWeb.RoutingRulesLive.EditorTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule editor conditions" do
    setup %{conn: conn} do
      # Create test tenant and user
      tenant = create_tenant(%{name: "Test Tenant"})

      user =
        create_user(%{
          email: "test_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Create a test routing rule
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Test Rule",
            host_pattern: "*.test.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      conn = log_in_user(conn, user)

      {:ok, conn: conn, tenant: tenant, user: user, rule: rule}
    end

    test "displays existing conditions correctly", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      html = render(view)

      # Check that conditions are displayed
      assert html =~ "Conditions"
      assert html =~ "/api/*"
      assert html =~ "GET"
    end

    @tag :skip
    test "can add a new condition", %{conn: conn, rule: rule, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Add a new condition using the select dropdown
      view
      |> element("select[name=\"condition_type\"]")
      |> render_change(%{"condition_type" => "headers"})

      # Submit the form with the existing data
      view
      |> form("form", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify the condition was saved
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)

      # The rule should now have a headers condition added
      assert length(updated_rule.conditions) >= 2

      # Check that a headers condition exists
      headers_condition =
        Enum.find(updated_rule.conditions, fn c ->
          c["type"] == "headers"
        end)

      assert headers_condition
    end

    @tag :skip
    test "can remove a condition", %{conn: conn, rule: rule, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Remove the first condition
      view
      |> element("[phx-click=\"remove_condition\"][phx-value-key=\"item_0\"]")
      |> render_click()

      # Save the rule - use the form element without ID
      view
      |> form("form", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify the condition was removed
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert length(updated_rule.conditions) == 1
      assert Enum.at(updated_rule.conditions, 0)["type"] == "method"
    end

    @tag :skip
    test "can update condition values", %{conn: conn, rule: rule, tenant: tenant} do
      {:ok, view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Verify initial conditions are shown
      assert html =~ "GET"
      assert html =~ "/api/*"

      # Update the method condition from GET to POST by clicking the radio button
      view
      |> element("input[type=\"radio\"][value=\"POST\"]")
      |> render_click()

      # Submit the form
      view
      |> form("form", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify the conditions were updated
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)

      # At least one of the conditions should have changed
      assert updated_rule.conditions != rule.conditions
    end

    @tag :skip
    test "conditions persist after save and reload", %{conn: conn, rule: rule, tenant: tenant} do
      # First update the rule with new conditions
      rule =
        rule
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{"type" => "scheme", "value" => "https"},
              %{"type" => "port", "value" => "443"},
              %{"type" => "headers", "name" => "X-API-Key", "pattern" => "*"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!(tenant: tenant.id)

      # Load the editor
      {:ok, view, html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Verify all conditions are displayed
      assert html =~ "https"
      assert html =~ "443"
      # Check that conditions are being rendered
      assert html =~ "condition" or html =~ "Condition"

      # Save without changes
      view
      |> form("form", %{
        "routing_rule" => %{
          "name" => rule.name,
          "host_pattern" => rule.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify in database that conditions persisted
      saved_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false, tenant: tenant.id)
      assert length(saved_rule.conditions) == 3

      # Check specific conditions were saved
      scheme_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "scheme" end)
      assert scheme_condition["value"] == "https"

      port_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "port" end)
      assert port_condition["value"] == "443"

      headers_condition = Enum.find(saved_rule.conditions, fn c -> c["type"] == "headers" end)
      assert headers_condition["name"] == "X-API-Key"
    end
  end
end
