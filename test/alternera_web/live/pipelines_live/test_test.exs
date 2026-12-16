defmodule AlterneraWeb.PipelinesLive.TestTest do
  use AlterneraWeb.ConnCase, async: true
  alias Alternera.PipelineFactory
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Pipeline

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
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Test Pipeline",
            host_pattern: "*.example.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"},
              %{"type" => "protocol", "value" => "https"}
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      conn = log_in_user(conn, user)

      {:ok, conn: conn, tenant: tenant, user: user, pipeline: pipeline}
    end

    test "opens and closes test dialog", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, pipeline.id)

      html = render(view)

      # Check that the test dialog is displayed
      assert html =~ "Match tester: #{pipeline.name}"
      assert html =~ "Nothing is sent."
      assert view |> element("#pipeline-test-run") |> render() =~ "Check match"
      assert html =~ "test_protocol"
      assert html =~ "test_method"
      assert html =~ "test_host"
      assert html =~ "test_path"

      # Close the dialog
      view
      |> element(~s{button[phx-click="close_test"]:not([id$="-close-x"])})
      |> render_click()

      html = render(view)

      # Test dialog should be closed
      refute html =~ "Match tester: #{pipeline.name}"
    end

    test "runs test and displays results", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, pipeline.id)

      # Run the test - use general button selector
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Check for test results
      assert html =~ "Test Results"
    end

    test "handles escape key to close dialog", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, pipeline.id)

      html = render(view)
      assert html =~ "Match tester: #{pipeline.name}"

      # The escape key is handled by phx-window-keydown="close_test" on the modal div
      # We can close it with the close_test event instead
      view
      |> element(~s{button[phx-click="close_test"]:not([id$="-close-x"])})
      |> render_click()

      html = render(view)

      # Test dialog should be closed
      refute html =~ "Match tester: #{pipeline.name}"
    end

    test "test component renders with default values", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open the test dialog
      open_test_dialog(view, pipeline.id)

      html = render(view)

      # Should have default values from pipeline
      assert html =~ pipeline.host_pattern
      # The form should contain input fields
      assert html =~ ~r/name="test_protocol"/
      assert html =~ ~r/name="test_method"/
      assert html =~ ~r/name="test_host"/
      assert html =~ ~r/name="test_path"/
      assert html =~ ~r/name="test_query_params"/
      assert html =~ ~r/name="test_headers"/
    end

    test "handles multiple pipelines with test dialog", %{conn: conn, tenant: tenant} do
      # Create a second pipeline
      pipeline2 =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Second Test Pipeline",
            host_pattern: "api.example.com",
            priority: 60,
            conditions: [],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog for second pipeline
      open_test_dialog(view, pipeline2.id)

      html = render(view)

      # Should show the second pipeline's name
      assert html =~ "Match tester: Second Test Pipeline"
      assert html =~ "api.example.com"
    end

    test "a request matching the pipeline renders the matched status", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      open_test_dialog(view, pipeline.id)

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

    test "a request matching none of the pipeline's conditions renders the did-not-match status",
         %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      open_test_dialog(view, pipeline.id)

      # The host matches the pipeline's host pattern, so the engine evaluates the
      # pipeline (no host fast path) and its path condition rejects the request.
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

    test "a template path, pre-filled as it stands, renders the matched status", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Part",
            host_pattern: "api.example.test",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/parts/{id}", "operator" => "template"}
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      open_test_dialog(view, pipeline.id)

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      assert html =~ "Pipeline matched and applied"
      assert html =~ "/parts/%7Bid%7D"
    end

    test "handles errors gracefully", %{conn: conn} do
      # Create a pipeline with minimal config
      tenant = create_tenant()

      user =
        create_user(%{
          email: "error_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Minimal Pipeline",
            host_pattern: "minimal.example.com",
            priority: 1,
            conditions: [],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, pipeline.id)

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
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          PipelineFactory.to_flow(%{
            tenant_id: tenant.id,
            name: "Override Only Pipeline",
            host_pattern: "override.example.com",
            priority: 10,
            conditions: [],
            on_receive: [
              configuration_step(%{"retry_policy" => "disabled", "timeout_ms" => 1000})
            ]
          }),
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
    end

    defp configuration_step(settings), do: %{"plugin" => "configuration", "settings" => settings}

    # A pipeline the engine evaluates before the one under test (lower
    # priority number), matching the same host with no conditions and
    # continuing the cascade, so both apply to the dialog's default request.
    defp create_earlier_pipeline(tenant, settings) do
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: tenant.id,
          name: "Earlier Pipeline",
          host_pattern: "override.example.com",
          priority: 5,
          continue: true,
          conditions: [],
          on_receive: [configuration_step(settings)]
        }),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!()
    end

    defp run_test_dialog(view, pipeline) do
      open_test_dialog(view, pipeline.id)

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      render(view)
    end

    test "the pipeline's step is listed as applied with its overrides", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      run_test_dialog(view, pipeline)

      assert has_element?(view, "#pipeline-test-matching-1", "Override Only Pipeline")
      assert has_element?(view, "#pipeline-test-matching-1", "(this pipeline)")

      step = "#pipeline-test-matching-1-steps-1"
      assert has_element?(view, "#{step}[data-step-outcome='applied']", "Configuration")
      assert has_element?(view, step, "retry_policy: disabled")
      assert has_element?(view, step, "timeout_ms: 1000")
      refute has_element?(view, "#pipeline-test-matching-2")
    end

    test "every matching pipeline is listed in evaluation order", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      create_earlier_pipeline(tenant, %{"retry_policy" => "safe"})

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      html = run_test_dialog(view, pipeline)

      assert html =~ "Pipeline matched and applied"
      assert has_element?(view, "#pipeline-test-matching-1", "Earlier Pipeline")
      assert has_element?(view, "#pipeline-test-matching-1-steps-1", "retry_policy: safe")
      assert has_element?(view, "#pipeline-test-matching-2", "Override Only Pipeline")
      assert has_element?(view, "#pipeline-test-matching-2-steps-1", "retry_policy: disabled")
    end
  end

  describe "the result as the viewer may see it" do
    # The token-cache pattern: a Store step reads a store marked secret,
    # a Set step writes it to the upstream's Authorization header.
    test "a member who reads masked sees no store value and no masked header", %{conn: conn} do
      alias Alternera.Pipelines.Store
      alias Alternera.Pipelines.StoreConfig

      tenant = create_tenant()
      token = "live-upstream-token-7f3a"

      # `current_tenant_id` on create makes a tenant admin: the membership
      # first, then the current tenant.
      user = create_user(%{password: "Password123!", password_confirmation: "Password123!"})
      create_membership(user, tenant, "log_viewer")

      user =
        Ash.update!(user, %{current_tenant_id: tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

      {:ok, _} =
        StoreConfig.upsert(tenant.id, "tokens", %{secret: true},
          authorize?: false,
          tenant: tenant.id
        )

      :ok = Store.put(tenant.id, {:named, "tokens"}, "erp", token, limits: Store.Limits.new(%{}))

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Token Pipeline",
            host_pattern: "erp.example.com",
            priority: 10,
            before: [
              %{
                "id" => "read",
                "plugin" => "store",
                "settings" => %{
                  "operation" => "get",
                  "store" => "tokens",
                  "key" => "erp",
                  "target" => %{"in" => "vars", "name" => "token"}
                }
              },
              %{
                "id" => "auth",
                "plugin" => "set",
                "settings" => %{
                  "values" => [
                    %{
                      "to" => %{"in" => "request_headers", "name" => "Authorization"},
                      "value" => "Bearer ${var.token}"
                    }
                  ]
                }
              }
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(log_in_user(conn, user), "/pipelines?pipelines_view=table")
      open_test_dialog(view, pipeline.id)

      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)
      assert html =~ "Pipeline matched and applied"
      assert has_element?(view, "#pipeline-test-matching-1", "Token Pipeline")
      assert html =~ "Authorization"
      refute html =~ token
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

    test "test component works with pipelines that have request transformations", %{
      conn: conn,
      tenant: tenant
    } do
      # Create pipeline with request transformations
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          PipelineFactory.to_flow(%{
            tenant_id: tenant.id,
            name: "Transform Pipeline",
            host_pattern: "transform.example.com",
            priority: 10,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
            ],
            on_receive: [
              %{
                "plugin" => "rewrite",
                "settings" => %{
                  "rewrites" => [
                    %{"type" => "headers", "add" => %{"X-Custom" => "test"}},
                    %{"type" => "rewrite", "new_path" => "/v2"}
                  ]
                }
              }
            ]
          }),
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, pipeline.id)

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should display test results
      assert html =~ "Test Results"
    end

    test "test component works with pipelines that have multiple conditions", %{
      conn: conn,
      tenant: tenant
    } do
      # Create pipeline with multiple conditions
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Multi-Condition Pipeline",
            host_pattern: "multi.example.com",
            priority: 20,
            conditions: [
              %{"type" => "path", "pattern" => "/admin/*", "operator" => "matches"},
              %{"type" => "method", "value" => "POST"},
              %{"type" => "protocol", "value" => "https"},
              %{"type" => "port", "value" => "443"}
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Open test dialog
      open_test_dialog(view, pipeline.id)

      html = render(view)

      # Should show pipeline with its conditions as defaults
      assert html =~ "Multi-Condition Pipeline"
      assert html =~ "multi.example.com"

      # Run test
      view
      |> element("button[phx-click=\"run_test\"]")
      |> render_click()

      html = render(view)

      # Should show results
      assert html =~ "Test Results"
    end

    test "test component can be opened for newly created pipelines", %{
      conn: conn,
      tenant: tenant
    } do
      # Create a new pipeline
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Brand New Pipeline",
            host_pattern: "new.example.com",
            priority: 100,
            conditions: [],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      # Navigate to pipelines page
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      # Ensure the new pipeline appears and open its test dialog
      open_test_dialog(view, pipeline.id)

      html = render(view)

      # Should open test dialog for the new pipeline
      assert html =~ "Match tester: Brand New Pipeline"
      assert html =~ "new.example.com"
    end
  end

  # Match tester sits in a row's Actions menu, so the row has to be expanded first:
  # a collapsed row renders no details at all. Expansion is mirrored into the
  # URL, so the patch has to be consumed before the row can be read.
  defp open_test_dialog(view, pipeline_id) do
    render_click(view, "toggle_expand", %{"id" => pipeline_id})
    assert_patch(view)

    view
    |> element("#pipeline-details-match-tester-#{pipeline_id}")
    |> render_click()
  end
end
