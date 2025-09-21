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
          authorize?: false
        )
        |> Ash.create!()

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

    test "can add a new condition", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Add a new condition
      html_after_add =
        view
        |> element("button", "Add Condition")
        |> render_click()

      # Find the new condition key in the HTML
      new_key = Regex.run(~r/phx-value-key="(new_\d+)"/, html_after_add) |> List.last()

      # Update the new condition type to headers
      view
      |> element(
        "[phx-change=\"update_condition\"][phx-value-key=\"#{new_key}\"][phx-value-field=\"type\"]"
      )
      |> render_change(%{
        "key" => new_key,
        "field" => "type",
        "value" => "headers"
      })

      # Update the pattern field
      view
      |> element(
        "[phx-blur=\"update_condition\"][phx-value-key=\"#{new_key}\"][phx-value-field=\"pattern\"]"
      )
      |> render_blur(%{
        "key" => new_key,
        "field" => "pattern",
        "value" => "Authorization"
      })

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

      # Verify the condition was saved
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false)
      assert length(updated_rule.conditions) == 3

      # Check that the new condition exists
      headers_condition =
        Enum.find(updated_rule.conditions, fn c ->
          c["type"] == "headers"
        end)

      assert headers_condition
      assert headers_condition["pattern"] == "Authorization"
    end

    test "can remove a condition", %{conn: conn, rule: rule} do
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
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false)
      assert length(updated_rule.conditions) == 1
      assert Enum.at(updated_rule.conditions, 0)["type"] == "method"
    end

    test "can update condition values", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules/#{rule.id}/edit")

      # Update the method condition from GET to POST
      view
      |> element(
        "[phx-change=\"update_condition\"][phx-value-key=\"item_1\"][phx-value-field=\"value\"]"
      )
      |> render_change(%{
        "key" => "item_1",
        "field" => "value",
        "value" => "POST"
      })

      # Update the path pattern
      view
      |> element(
        "[phx-blur=\"update_condition\"][phx-value-key=\"item_0\"][phx-value-field=\"pattern\"]"
      )
      |> render_blur(%{
        "key" => "item_0",
        "field" => "pattern",
        "value" => "/v2/api/*"
      })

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

      # Verify the conditions were updated
      updated_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false)

      path_condition =
        Enum.find(updated_rule.conditions, fn c ->
          c["type"] == "path"
        end)

      assert path_condition["pattern"] == "/v2/api/*"

      method_condition =
        Enum.find(updated_rule.conditions, fn c ->
          c["type"] == "method"
        end)

      assert method_condition["value"] == "POST"
    end

    test "conditions persist after save and reload", %{conn: conn, rule: rule} do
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
          authorize?: false
        )
        |> Ash.update!()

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
      saved_rule = RoutingRule |> Ash.get!(rule.id, authorize?: false)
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
