defmodule ReactiveProxyWeb.TestsListTabTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Test Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "admin_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    conn = log_in_user(conn, user)

    {:ok, conn: conn, tenant: tenant, user: user}
  end

  defp create_test_record(tenant, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      name: "Test Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      response_text_body: ~s({"ok": true}),
      conditions: %{
        "0" => %{"type" => "method", "value" => "GET"},
        "1" => %{"type" => "path", "pattern" => "/api/test", "operator" => "matches"}
      }
    }

    attrs = Map.merge(default_attrs, attrs)

    Test
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_test_execution(tenant, test, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      test_id: test.id,
      execution_type: :mock,
      execution_result: :success,
      match_type: :conditions,
      matched_conditions: %{"method" => "GET"},
      triggered_by: :manual,
      matching_duration_ms: 5,
      execution_duration_ms: 10
    }

    attrs = Map.merge(default_attrs, attrs)

    TestExecution
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Use the main-row-content div (not the collapse button) for expand clicks
  defp expand_test_row(view, test_id) do
    view
    |> element(~s(div.main-row-content[phx-click="toggle_expand"][phx-value-id="#{test_id}"]))
    |> render_click()
  end

  # Use the collapse button for collapse clicks
  defp collapse_test_row(view, test_id) do
    view
    |> element(~s(button.collapse-btn[phx-click="toggle_expand"][phx-value-id="#{test_id}"]))
    |> render_click()
  end

  defp expand_executions_section(view, test_id) do
    view
    |> element(
      ~s([phx-click="toggle_section"][phx-value-test-id="#{test_id}"][phx-value-section="executions"])
    )
    |> render_click()
  end

  describe "flat table view - expand test row" do
    test "expanding test row and executions section shows execution entries", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :success,
          triggered_by: :manual
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      html = render(view)

      # Verify execution entries are rendered - check for execution ID element and icon
      assert html =~ "Recent Executions"
      assert html =~ execution.id
      assert html =~ "hero-check-circle"
      assert html =~ "manual"
    end

    test "collapsing test row hides expanded content via display:none", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)
      create_test_execution(tenant, test_record)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Verify expanded content is visible (display: block)
      html = render(view)
      assert html =~ "display: block"

      collapse_test_row(view, test_record.id)

      html = render(view)
      # After collapse, expanded details should be hidden (display: none, no display: block)
      refute html =~ "display: block"
    end
  end

  describe "tree/labels view - expand test row" do
    test "expanding test in tree view and showing executions", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          labels: %{"env" => "staging"}
        })

      create_test_execution(tenant, test_record, %{execution_result: :success})

      # Use group_by to build the tree with "env" as grouping key
      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=env")

      html = render(view)
      # The tree should show the group node
      assert html =~ "staging"

      # Expand the group node - path is "0" (first group)
      view
      |> element(~s([phx-click="toggle_labels_node"][phx-value-path="0"]))
      |> render_click()

      html = render(view)
      assert html =~ test_record.name

      # Expand the test row in the tree
      view
      |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
      |> render_click()

      # Expand the executions section
      expand_executions_section(view, test_record.id)

      html = render(view)
      assert html =~ "Recent Executions"
      assert html =~ "hero-check-circle"
    end

    test "labels view auto-groups by available label keys", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          labels: %{"env" => "prod"}
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels")

      html = render(view)
      # Auto-groups by "env" key, shows group node
      assert html =~ "prod"

      # Expand the group to see the test
      view
      |> element(~s([phx-click="toggle_labels_node"][phx-value-path="0"]))
      |> render_click()

      html = render(view)
      assert html =~ test_record.name
    end
  end

  describe "execution details modal" do
    test "clicking execution opens detail modal in table view", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :failure,
          failure_reason: "Expected status 200, got 500"
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      # Click on the execution to open modal
      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Execution Details"
      assert html =~ "failure"
      assert html =~ "Expected status 200, got 500"
    end

    test "closing execution details modal", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :success
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"])
      )
      |> render_click()

      assert render(view) =~ "Execution Details"

      # Close modal using the Close button (not the overlay)
      view
      |> element(~s(button[phx-click="close_execution_details"]))
      |> render_click()

      html = render(view)
      refute html =~ "Execution Details"
    end
  end

  describe "view mode switching" do
    test "switching from table to labels view", %{conn: conn, tenant: tenant} do
      create_test_record(tenant, %{
        labels: %{"env" => "prod"}
      })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      html = render(view)
      assert html =~ "data-palette-section=\"Tests\""

      # Switch to labels view
      view
      |> element(~s(button[phx-click="switch_view"][phx-value-mode="labels"]))
      |> render_click()

      html = render(view)
      assert html =~ "data-palette-section=\"Labels View\""
    end

    test "switching from labels to table view", %{conn: conn, tenant: tenant} do
      create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels")

      # Switch to table view
      view
      |> element(~s(button[phx-click="switch_view"][phx-value-mode="table"]))
      |> render_click()

      html = render(view)
      assert html =~ "data-palette-section=\"Tests\""
    end
  end

  describe "refresh executions" do
    test "refresh button reloads execution data", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      html = render(view)
      assert html =~ "No executions yet"

      # Create an execution after the section was expanded
      execution = create_test_execution(tenant, test_record, %{execution_result: :success})

      # Refresh executions
      view
      |> element(~s([phx-click="refresh_executions"][phx-value-test-id="#{test_record.id}"]))
      |> render_click()

      html = render(view)
      assert html =~ execution.id
      refute html =~ "No executions yet"
    end
  end

  describe "test display" do
    test "test name and conditions are shown in expanded row", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          name: "My API Mock",
          description: "Mocks the API endpoint",
          conditions: %{
            "0" => %{"type" => "method", "value" => "POST"},
            "1" => %{"type" => "path", "pattern" => "/api/users", "operator" => "matches"}
          }
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      html = render(view)
      assert html =~ "My API Mock"
      assert html =~ "Mocks the API endpoint"

      expand_test_row(view, test_record.id)

      html = render(view)
      assert html =~ "Match Conditions"
      assert html =~ "POST"
    end

    test "empty executions section shows empty state", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      html = render(view)
      assert html =~ "No executions yet"
    end
  end
end
