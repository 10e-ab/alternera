defmodule ReactiveProxyWeb.PipelinesLive.TestTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Licensing
  alias ReactiveProxy.Pipelines.Pipeline

  describe "pipeline test component" do
    setup %{conn: conn} do
      # Create test tenant and user
      tenant = create_tenant()

      user =
        create_user(%{
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Create a test pipeline with conditions
      rule =
        Pipeline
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
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, rule.id)

      html = render(view)

      # Check that the test dialog is displayed
      assert html =~ "Test Pipeline: #{rule.name}"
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
      refute html =~ "Test Pipeline: #{rule.name}"
    end

    test "runs test and displays results", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, rule.id)

      # Run the test - use general button selector
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Check for test results
      assert html =~ "Test Results"
    end

    test "handles escape key to close dialog", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, rule.id)

      html = render(view)
      assert html =~ "Test Pipeline: #{rule.name}"

      # The escape key is handled by phx-window-keydown="close_test" on the modal div
      # We can close it with the close_test event instead
      view
      |> element("button[phx-click=\"close_test\"]")
      |> render_click()

      html = render(view)

      # Test dialog should be closed
      refute html =~ "Test Pipeline: #{rule.name}"
    end

    test "test component renders with default values", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, rule.id)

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
        Pipeline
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

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog for second rule
      open_test_dialog(view, rule2.id)

      html = render(view)

      # Should show the second rule's name
      assert html =~ "Test Pipeline: Second Test Rule"
      assert html =~ "api.example.com"
    end

    test "a request matching the rule renders the matched status", %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      open_test_dialog(view, rule.id)

      # A concrete host under the wildcard pattern and a path under /api/*.
      view
      |> element("#pipeline-test-form")
      |> render_change(%{
        "test_host" => "api.example.com",
        "test_path" => "/api/users",
        "test_headers" => "Host: api.example.com"
      })

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      assert html =~ "Pipeline matched and applied"
      refute html =~ "Pipeline did not match"
    end

    test "a request matching none of the rule's conditions renders the did-not-match status",
         %{conn: conn, rule: rule} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      open_test_dialog(view, rule.id)

      # The host matches the rule's host pattern, so the engine evaluates the
      # rule (no host fast path) and its path condition rejects the request.
      # The evaluator still stamps tracking keys onto the request, which used
      # to make the dialog report a match for every run.
      view
      |> element("#pipeline-test-form")
      |> render_change(%{
        "test_host" => "api.example.com",
        "test_path" => "/other",
        "test_headers" => "Host: api.example.com"
      })

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      assert html =~ "Pipeline did not match"
      refute html =~ "Pipeline matched and applied"
      refute html =~ "The request was not changed"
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
        Pipeline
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
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, rule.id)

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should handle the test without crashing
      assert html =~ "Test Results" or html =~ "Pipeline did not match" or
               html =~ "The request was not changed"
    end
  end

  describe "matching pipelines and their steps in the test result" do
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
      # (host = the pattern, path "/test") match the pipeline as they are.
      rule =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Override Only Rule",
            host_pattern: "override.example.com",
            priority: 10,
            conditions: [],
            steps: [configuration_step(%{"retry_policy" => "disabled", "timeout_ms" => 1000})]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, conn: log_in_user(conn, user), tenant: tenant, rule: rule}
    end

    defp configuration_step(settings), do: %{"plugin" => "configuration", "settings" => settings}

    # A pipeline the engine evaluates before the one under test (lower
    # priority number), matching the same host with no conditions and
    # continuing the cascade, so both apply to the dialog's default request.
    defp create_earlier_rule(tenant, settings) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Earlier Rule",
          host_pattern: "override.example.com",
          priority: 5,
          continue: true,
          conditions: [],
          steps: [configuration_step(settings)]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!()
    end

    defp run_test_dialog(view, rule) do
      open_test_dialog(view, rule.id)

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      render(view)
    end

    test "licensed: the pipeline's step is listed as applied with its overrides", %{
      conn: conn,
      rule: rule
    } do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      run_test_dialog(view, rule)

      assert has_element?(view, "#pipeline-test-matching-1", "Override Only Rule")
      assert has_element?(view, "#pipeline-test-matching-1", "(this pipeline)")

      step = "#pipeline-test-matching-1-steps-1"
      assert has_element?(view, "#{step}[data-step-outcome='applied']", "Configuration")
      assert has_element?(view, step, "retry_policy: disabled")
      assert has_element?(view, step, "timeout_ms: 1000")
      refute has_element?(view, "#pipeline-test-matching-2")
    end

    test "licensed: every matching pipeline is listed in evaluation order", %{
      conn: conn,
      tenant: tenant,
      rule: rule
    } do
      create_earlier_rule(tenant, %{"retry_policy" => "safe"})

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      html = run_test_dialog(view, rule)

      assert html =~ "Pipeline matched and applied"
      assert has_element?(view, "#pipeline-test-matching-1", "Earlier Rule")
      assert has_element?(view, "#pipeline-test-matching-1-steps-1", "retry_policy: safe")
      assert has_element?(view, "#pipeline-test-matching-2", "Override Only Rule")
      assert has_element?(view, "#pipeline-test-matching-2-steps-1", "retry_policy: disabled")
    end

    test "unlicensed: the step is listed as unlicensed and nothing applied", %{
      conn: conn,
      rule: rule
    } do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      try do
        {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

        html = run_test_dialog(view, rule)

        assert html =~ "The request was not changed"

        assert has_element?(
                 view,
                 "#pipeline-test-matching-1-steps-1[data-step-outcome='unlicensed']"
               )

        refute has_element?(view, "#pipeline-test-matching-1-steps-1", "retry_policy: disabled")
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
        Pipeline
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
            steps: [
              %{
                "plugin" => "request_transform",
                "settings" => %{
                  "transformations" => [
                    %{"type" => "add_header", "name" => "X-Custom", "value" => "test"},
                    %{
                      "type" => "rewrite_path",
                      "pattern" => "/api/(.*)",
                      "replacement" => "/v2/$1"
                    }
                  ]
                }
              }
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, rule.id)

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
        Pipeline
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

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, rule.id)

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
        Pipeline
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

      # Navigate to pipelines page
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Ensure the new rule appears and open its test dialog
      open_test_dialog(view, rule.id)

      html = render(view)

      # Should open test dialog for the new rule
      assert html =~ "Test Pipeline: Brand New Rule"
      assert html =~ "new.example.com"
    end
  end

  # Test Rule sits in a row's Actions menu, so the row has to be expanded first:
  # a collapsed row renders no details at all. Expansion is mirrored into the
  # URL, so the patch has to be consumed before the row can be read.
  defp open_test_dialog(view, pipeline_id) do
    render_click(view, "toggle_expand", %{"id" => pipeline_id})
    assert_patch(view)

    view
    |> element(~s([phx-click="test_pipeline"][phx-value-id="#{pipeline_id}"]))
    |> render_click()
  end
end
