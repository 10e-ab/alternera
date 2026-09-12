defmodule ReactiveProxyWeb.RoutingRulesLive.TestTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.RoutingRules.RoutingRule

  describe "routing rule test component" do
    setup %{conn: conn} do
      # Create test tenant and user
      tenant = create_tenant()

      user =
        create_user(%{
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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open the test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open the test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open the test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open the test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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

      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open test dialog for second rule
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule2.id}"]))
      |> render_click()

      html = render(view)

      # Should show the second rule's name
      assert html =~ "Test Rule: Second Test Rule"
      assert html =~ "api.example.com"
    end

    test "test results show matched or not matched status", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open the test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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

    test "a request matching the rule renders the matched status", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
      |> render_click()

      # A concrete host under the wildcard pattern and a path under /api/*.
      view
      |> element("#rule-test-form")
      |> render_change(%{
        "test_host" => "api.example.com",
        "test_path" => "/api/users",
        "test_headers" => "Host: api.example.com"
      })

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      assert html =~ "Rule matched and applied"
      refute html =~ "Rule did not match"
    end

    test "a request matching none of the rule's conditions renders the did-not-match status",
         %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
      |> render_click()

      # The host matches the rule's host pattern, so the engine evaluates the
      # rule (no host fast path) and its path condition rejects the request.
      # The evaluator still stamps tracking keys onto the request, which used
      # to make the dialog report a match for every run.
      view
      |> element("#rule-test-form")
      |> render_change(%{
        "test_host" => "api.example.com",
        "test_path" => "/other",
        "test_headers" => "Host: api.example.com"
      })

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      assert html =~ "Rule did not match"
      refute html =~ "Rule matched and applied"
      refute html =~ "No transformations applied"
    end

    test "handles errors gracefully", %{conn: conn} do
      # Create a rule with minimal config
      tenant = create_tenant()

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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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

  describe "configuration overrides in the test result" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "overrides_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # No conditions and a literal host pattern, so the dialog's defaults
      # (host = the pattern, path "/test") match the rule as they are.
      rule =
        RoutingRule
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Override Only Rule",
            host_pattern: "override.example.com",
            priority: 10,
            conditions: [],
            metadata: %{"retry_policy" => "disabled", "timeout_ms" => 1000}
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    # A rule the engine evaluates before the rule under test (lower priority
    # number), matching the same host with no conditions and continuing the
    # cascade, so both rules apply to the dialog's default request.
    defp create_earlier_rule(tenant, metadata) do
      RoutingRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Earlier Rule",
          host_pattern: "override.example.com",
          priority: 5,
          continue: true,
          conditions: [],
          metadata: metadata
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!()
    end

    defp update_rule_metadata(rule, tenant, metadata) do
      rule
      |> Ash.Changeset.for_update(:update, %{metadata: metadata},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()
    end

    defp run_test_dialog(view, rule) do
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
      |> render_click()

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      render(view)
    end

    test "licensed: the effective overrides are listed", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      html = run_test_dialog(view, rule)

      # The list badge behind the dialog carries the same words in its
      # title, so match the result's list items, not the whole page.
      assert html =~ ~r|<li>\s*Retry policy override: disabled\s*</li>|
      assert html =~ ~r|<li>\s*Timeout override: 1000 ms\s*</li>|
      refute html =~ "No transformations applied"
      refute html =~ "not applied"
    end

    test "licensed: only the overrides the rule under test contributed are listed",
         %{conn: conn, tenant: tenant, rule: rule} do
      create_earlier_rule(tenant, %{"timeout_ms" => 1000})
      rule = update_rule_metadata(rule, tenant, %{"retry_policy" => "disabled"})

      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      html = run_test_dialog(view, rule)

      assert html =~ "Rule matched and applied"
      assert html =~ ~r|<li>\s*Retry policy override: disabled\s*</li>|
      # The request runs with the earlier rule's timeout, but that is not
      # this rule's doing.
      refute html =~ ~r|<li>\s*Timeout override: 1000 ms\s*</li>|
      refute html =~ "shadowed by an earlier rule"
    end

    test "licensed: an override an earlier rule already set is reported as shadowed",
         %{conn: conn, tenant: tenant, rule: rule} do
      create_earlier_rule(tenant, %{"retry_policy" => "safe"})
      rule = update_rule_metadata(rule, tenant, %{"retry_policy" => "disabled"})

      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      html = run_test_dialog(view, rule)

      assert html =~ "Rule matched and applied"

      assert html =~
               ~r|<li>\s*Retry policy override: disabled shadowed by an earlier rule\s*</li>|

      refute html =~ ~r|<li>\s*Retry policy override: safe\s*</li>|
    end

    test "unlicensed: the overrides are reported as not applied", %{conn: conn, rule: rule} do
      Licensing.put_test_override(:features, %{rule_overrides: false})

      try do
        {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

        html = run_test_dialog(view, rule)

        assert html =~ "No transformations applied"
        refute html =~ ~r|<li>\s*Retry policy override: disabled\s*</li>|

        assert html =~
                 "Configuration overrides (retry_policy, timeout_ms) not applied: the rule_overrides feature is not licensed"
      after
        Licensing.delete_test_override(:features)
      end
    end
  end

  describe "test component integration" do
    setup %{conn: conn} do
      tenant = create_tenant()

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

      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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

      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Open test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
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
      {:ok, view, _html} = live(conn, "/routing-rules?rules_view=table")

      # Ensure the new rule appears and open its test dialog
      view
      |> element(~s([phx-click="test_rule"][phx-value-id="#{rule.id}"]))
      |> render_click()

      html = render(view)

      # Should open test dialog for the new rule
      assert html =~ "Test Rule: Brand New Rule"
      assert html =~ "new.example.com"
    end
  end
end
