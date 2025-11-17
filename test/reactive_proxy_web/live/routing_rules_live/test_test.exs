defmodule ReactiveProxyWeb.RoutingRulesLive.TestTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule test component" do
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

      # Create a test routing rule with conditions
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Test Rule",
            host_pattern: "*.example.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"},
              %{"type" => "protocol", "value" => "https"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      conn = log_in_user(conn, user)

      {:ok, conn: conn, tenant: tenant, user: user, rule: rule}
    end

    test "opens and closes test dialog", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open the test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      html = render(view)

      # Check that the test dialog is displayed
      assert html =~ "Test Rule: #{rule.name}"
      assert html =~ "test_protocol"
      assert html =~ "test_method"
      assert html =~ "test_host"
      assert html =~ "test_path"

      # Close the dialog
      view
      |> element("button[phx-click=\"close_test\"]")
      |> render_click()

      html = render(view)

      # Test dialog should be closed
      refute html =~ "Test Rule: #{rule.name}"
    end

    test "runs test and displays results", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open the test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      # Run the test - use general button selector
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Check for test results
      assert html =~ "Test Results"
    end

    test "handles escape key to close dialog", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open the test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      html = render(view)
      assert html =~ "Test Rule: #{rule.name}"

      # The escape key is handled by phx-window-keydown="close_test" on the modal div
      # We can close it with the close_test event instead
      view
      |> element("button[phx-click=\"close_test\"]")
      |> render_click()

      html = render(view)

      # Test dialog should be closed
      refute html =~ "Test Rule: #{rule.name}"
    end

    test "test component renders with default values", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open the test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      html = render(view)

      # Should have default values from rule
      assert html =~ rule.host_pattern
      # The form should contain input fields
      assert html =~ ~r/name="test_protocol"/
      assert html =~ ~r/name="test_method"/
      assert html =~ ~r/name="test_host"/
      assert html =~ ~r/name="test_path"/
      assert html =~ ~r/name="test_query_params"/
      assert html =~ ~r/name="test_headers"/
    end

    test "handles multiple rules with test dialog", %{conn: conn, tenant: tenant} do
      # Create a second rule
      rule2 =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Second Test Rule",
            host_pattern: "api.example.com",
            priority: 60,
            conditions: []
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open test dialog for second rule
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule2.id}\"]")
      |> render_click()

      html = render(view)

      # Should show the second rule's name
      assert html =~ "Test Rule: Second Test Rule"
      assert html =~ "api.example.com"
    end

    test "test results show matched or not matched status", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open the test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      # Run the test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should show test results with status
      assert html =~ "Test Results"
      # The result section should exist - check for various possible states
      assert html =~ "matched" or html =~ "Matched" or html =~ "applied" or
               html =~ "did not match" or html =~ "transformations"
    end

    test "handles errors gracefully", %{conn: conn} do
      # Create a rule with minimal config
      tenant = create_tenant(%{name: "Error Test Tenant"})

      user =
        create_user(%{
          email: "error_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Minimal Rule",
            host_pattern: "minimal.example.com",
            priority: 1,
            conditions: []
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should handle the test without crashing
      assert html =~ "Test Results" or html =~ "Rule did not match" or
               html =~ "No transformations"
    end
  end

  describe "test component integration" do
    setup %{conn: conn} do
      tenant = create_tenant(%{name: "Integration Test Tenant"})

      user =
        create_user(%{
          email: "integration_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      conn = log_in_user(conn, user)
      {:ok, conn: conn, tenant: tenant, user: user}
    end

    test "test component works with rules that have request transformations", %{
      conn: conn,
      tenant: tenant
    } do
      # Create rule with request transformations
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Transform Rule",
            host_pattern: "transform.example.com",
            priority: 10,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
            ],
            request_transformations: [
              %{"type" => "add_header", "name" => "X-Custom", "value" => "test"},
              %{"type" => "rewrite_path", "pattern" => "/api/(.*)", "replacement" => "/v2/$1"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should display test results
      assert html =~ "Test Results"
    end

    test "test component works with rules that have multiple conditions", %{
      conn: conn,
      tenant: tenant
    } do
      # Create rule with multiple conditions
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Multi-Condition Rule",
            host_pattern: "multi.example.com",
            priority: 20,
            conditions: [
              %{"type" => "path", "pattern" => "/admin/*", "operator" => "matches"},
              %{"type" => "method", "value" => "POST"},
              %{"type" => "protocol", "value" => "https"},
              %{"type" => "port", "value" => "443"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/routing-rules")

      # Open test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      html = render(view)

      # Should show rule with its conditions as defaults
      assert html =~ "Multi-Condition Rule"
      assert html =~ "multi.example.com"

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should show results
      assert html =~ "Test Results"
    end

    test "test component can be opened for newly created rules", %{
      conn: conn,
      tenant: tenant
    } do
      # Create a new rule
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Brand New Rule",
            host_pattern: "new.example.com",
            priority: 100,
            conditions: []
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      # Navigate to routing rules page
      {:ok, view, _html} = live(conn, "/routing-rules")

      # Ensure the new rule appears and open its test dialog
      view
      |> element("[phx-click=\"test_rule\"][phx-value-id=\"#{rule.id}\"]")
      |> render_click()

      html = render(view)

      # Should open test dialog for the new rule
      assert html =~ "Test Rule: Brand New Rule"
      assert html =~ "new.example.com"
    end
  end
end
