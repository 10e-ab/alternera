defmodule ReactiveProxyWeb.TestsListTabTest do
  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Tenant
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
      matching_duration_us: 5_000,
      execution_duration_us: 10_000
    }

    attrs = Map.merge(default_attrs, attrs)

    TestExecution
    |> Ash.Changeset.for_create(:create, attrs, authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Use the main-row-content div (not the collapse button) for expand clicks
  defp expand_test_row(view, test_id) do
    view
    |> element(~s([data-row-id="#{test_id}"] div.main-row-content))
    |> render_click()
  end

  # Collapsing is the same row-header click as expanding (the dedicated
  # Collapse button was removed from expanded views)
  defp collapse_test_row(view, test_id) do
    expand_test_row(view, test_id)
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
      |> element("#tree-group-toggle-0")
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
      |> element("#tree-group-toggle-0")
      |> render_click()

      html = render(view)
      assert html =~ test_record.name
    end
  end

  defp open_execution_modal(conn, test_record, execution) do
    {:ok, view, _html} = live(conn, "/tests?tests_view=table")

    expand_test_row(view, test_record.id)
    expand_executions_section(view, test_record.id)

    view
    |> element(~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"]))
    |> render_click()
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

    test "the modal shows the timing breakdown, not just a result badge", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          matching_duration_us: 606,
          execution_duration_us: 134
        })

      html = open_execution_modal(conn, test_record, execution)

      assert html =~ "Matching:"
      assert html =~ "606µs"
      assert html =~ "Execution:"
      assert html =~ "134µs"
      assert html =~ "Total:"
      assert html =~ "740µs"
    end

    test "a mock's response delay is shown and kept out of the total", %{
      conn: conn,
      tenant: tenant
    } do
      # The delay is slept inside the execution window and subtracted from it.
      # Subtracted but unreported, a 5-second mock reads as a few microseconds
      # of work with no hint of where the time went.
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          matching_duration_us: 600,
          execution_duration_us: 140,
          matched_conditions: %{"response_delay_us" => 80_000}
        })

      html = open_execution_modal(conn, test_record, execution)

      assert html =~ "Response Delay:"
      assert html =~ "80.0ms"
      assert html =~ "740µs"
    end

    test "the recorded payload renders through the shared body component", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          response_snapshot: %{
            status_code: 200,
            headers: %{"content-type" => "application/json"},
            body: ~s({"data":{"languages":["ab","ace"]}})
          }
        })

      html = open_execution_modal(conn, test_record, execution)

      # The shared component, not a bare <pre>: hook-driven, prettified, with
      # the copy control the monitor's body panels have.
      assert html =~ ~s(phx-hook="BodyDisplay")
      assert html =~ "languages"
      assert html =~ "execution-response-body-#{execution.id}"
    end

    test "the body controls are wired to a handler rather than raising", %{
      conn: conn,
      tenant: tenant
    } do
      # body_display always targets its caller, so a consumer without these
      # handlers raises on the first click.
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          response_snapshot: %{
            status_code: 200,
            headers: %{"content-type" => "application/json"},
            body: ~s({"outer":"{\\"inner\\":1}"})
          }
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      expand_test_row(view, test_record.id)
      expand_executions_section(view, test_record.id)

      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"])
      )
      |> render_click()

      assert view |> element(~s(button[phx-click="show_raw_body"])) |> render_click()
      assert view |> element(~s(button[phx-click="expand_nested_json"])) |> render_click()
      assert render(view) =~ "Execution Details"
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

  describe "toggle_enabled" do
    test "toggling enabled updates only the target test", %{conn: conn, tenant: tenant} do
      test_a = create_test_record(tenant, %{name: "Test A", enabled: true})
      _test_b = create_test_record(tenant, %{name: "Test B", enabled: true})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      html = render(view)
      # Both tests should be present
      assert html =~ "Test A"
      assert html =~ "Test B"

      # Disable test_a via toggle_enabled (status pill in the Status column)
      view
      |> element("#test-status-toggle-#{test_a.id}")
      |> render_click()

      html = render(view)
      # Test A should now show as disabled (aria-label changes)
      assert html =~ "Enable test: Test A"
      # Test B should still be enabled
      assert html =~ "Disable test: Test B"
    end

    test "re-enabling a disabled test updates correctly", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant, %{name: "Toggle Test", enabled: false})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      html = render(view)
      assert html =~ "Enable test: Toggle Test"

      # Enable the test (status pill in the Status column)
      view
      |> element("#test-status-toggle-#{test_record.id}")
      |> render_click()

      html = render(view)
      assert html =~ "Disable test: Toggle Test"
    end
  end

  describe "show_latest_execution modal" do
    test "show_latest_execution opens the execution details modal when failure badge exists", %{
      conn: conn,
      tenant: tenant
    } do
      test_record =
        create_test_record(tenant, %{
          name: "Failing Test",
          enabled: true
        })

      _execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :failure,
          failure_reason: "Status mismatch: expected 200, got 500"
        })

      # The last_execution_result aggregate is computed from executions,
      # so the LiveView will load it when rendering the test list.
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      # The failure badge should render since last_execution_result aggregate returns :failure
      assert has_element?(
               view,
               ~s(button[phx-click="show_latest_execution"][phx-value-test-id="#{test_record.id}"])
             )

      view
      |> element(
        ~s(button[phx-click="show_latest_execution"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Execution Details"
      assert html =~ "failure"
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

  describe "labels in expanded details" do
    test "labels shown in expanded table row", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          labels: %{"api" => "users-sapi", "env" => "staging"}
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      html = render(view)
      assert html =~ "Labels:"
      assert html =~ "api: users-sapi"
      assert html =~ "env: staging"
    end

    test "labels shown in expanded tree row", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          labels: %{"api" => "orders-sapi", "method" => "GET"}
        })

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=api")

      # Expand group
      view
      |> element("#tree-group-toggle-0")
      |> render_click()

      # Expand test
      view
      |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
      |> render_click()

      html = render(view)
      assert html =~ "Labels:"
      assert html =~ "api: orders-sapi"
      assert html =~ "method: GET"
    end

    test "labels not shown in table row (only in expanded details)", %{
      conn: conn,
      tenant: tenant
    } do
      create_test_record(tenant, %{
        labels: %{"api" => "hidden-label"}
      })

      {:ok, _view, html} = live(conn, "/tests?tests_view=table")

      # The label value should not appear in the collapsed row
      # (it was removed from the table column)
      # Label filter buttons should not be in the table rows (removed from table view)
      refute html =~ "phx-click=\"filter_by_label\""
    end
  end

  describe "failed badge opens latest execution" do
    test "failed badge in table view opens execution modal", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      create_test_execution(tenant, test_record, %{
        execution_result: :failure,
        failure_reason: "Status mismatch"
      })

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      # The failed badge should be a button
      assert view
             |> element(
               ~s(button[phx-click="show_latest_execution"][phx-value-test-id="#{test_record.id}"])
             )
             |> has_element?()

      # Click it
      view
      |> element(
        ~s(button[phx-click="show_latest_execution"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Execution Details"
      assert html =~ "failure"
    end

    test "failed badge in tree view opens execution modal", %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          labels: %{"env" => "test"}
        })

      create_test_execution(tenant, test_record, %{
        execution_result: :failure
      })

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=env")

      # Expand group
      view
      |> element("#tree-group-toggle-0")
      |> render_click()

      # Click the failed badge
      view
      |> element(
        ~s(button[phx-click="show_latest_execution"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Execution Details"
    end
  end

  describe "execution modal via URL" do
    test "execution_id URL param opens execution modal", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :failure,
          failure_reason: "Body mismatch"
        })

      {:ok, _view, html} = live(conn, "/tests?execution_id=#{execution.id}")

      assert html =~ "Execution Details"
      assert html =~ "failure"
    end

    test "closing execution modal with return_to navigates back", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      execution =
        create_test_execution(tenant, test_record, %{
          execution_result: :success
        })

      {:ok, view, html} =
        live(conn, "/tests?execution_id=#{execution.id}&return_to=%2Fmonitor")

      assert html =~ "Execution Details"

      # Close the modal - should navigate to /monitor
      view
      |> element(~s(button[phx-click="close_execution_details"]))
      |> render_click()

      assert_redirect(view, "/monitor")
    end
  end

  describe "updates available indicator" do
    test "shows count badge when updates available", %{conn: conn, tenant: tenant} do
      {test_record, _candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      html = render(view)
      assert html =~ "Updates Available:"
    end
  end

  describe "get_ignored_header_names/1" do
    alias ReactiveProxyWeb.Tests.TestsListTab

    test "returns empty map when no ignored patterns", %{tenant: tenant} do
      test_record = create_test_record(tenant)
      result = TestsListTab.get_ignored_header_names(test_record)
      assert result == %{}
    end

    test "returns test-level ignored headers with :test source", %{tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}, %{"name" => "date"}]
            }
          }
        })

      result = TestsListTab.get_ignored_header_names(test_record)
      assert result["x-request-id"] == :test
      assert result["date"] == :test
      assert map_size(result) == 2
    end

    test "returns tenant-level ignored headers with :tenant source", %{tenant: tenant} do
      # Add tenant-level ignore rule
      Tenant.update(
        tenant,
        %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "connection"}]
            }
          }
        },
        authorize?: false
      )

      test_record = create_test_record(tenant)
      result = TestsListTab.get_ignored_header_names(test_record)
      assert result["connection"] == :tenant
    end

    test "returns :both when header ignored at both levels", %{tenant: tenant} do
      Tenant.update(
        tenant,
        %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        },
        authorize?: false
      )

      test_record =
        create_test_record(tenant, %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        })

      result = TestsListTab.get_ignored_header_names(test_record)
      assert result["x-request-id"] == :both
    end
  end

  defp create_test_with_update_candidate(tenant) do
    test_record =
      create_test_record(tenant, %{
        update_available: true
      })

    # Create an update candidate with header diff
    candidate =
      ReactiveProxy.Testing.TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"headers" => "changed"},
          response_diff: "",
          headers_diff: %{
            "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"},
            "connection" => %{"change" => "added", "new" => "keep-alive"}
          },
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {test_record, candidate}
  end

  describe "skip/unskip header in diff modal" do
    test "skipping a header hides Ignore buttons and shows Include", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      # Before skip: Ignore and Skip buttons visible
      assert html =~ "phx-click=\"ignore_single_header\""
      assert html =~ "phx-click=\"skip_header\""

      # Skip the connection header
      view
      |> element(~s(button[phx-click="skip_header"][phx-value-header-name="connection"]))
      |> render_click()

      html = render(view)
      # After skip: Include button visible, Ignore buttons hidden for that header
      assert html =~ "phx-click=\"unskip_header\""
      # The skipped header row should be dimmed
      assert html =~ "opacity-40"
    end

    test "unskipping a header restores Ignore and Skip buttons", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      # Skip then unskip
      view
      |> element(~s(button[phx-click="skip_header"][phx-value-header-name="connection"]))
      |> render_click()

      view
      |> element(~s(button[phx-click="unskip_header"][phx-value-header-name="connection"]))
      |> render_click()

      html = render(view)
      # After unskip: Ignore and Skip buttons should be back
      assert html =~ "phx-click=\"ignore_single_header\""
      assert html =~ "phx-click=\"skip_header\""
    end
  end

  describe "ignore/unignore header events" do
    test "ignore_single_header adds header to test ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "Review Changes"
      assert html =~ "x-request-id"

      # Click ignore on x-request-id
      view
      |> element(
        ~s(button[phx-click="ignore_single_header"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      # Should now show as ignored with unignore button
      assert html =~ "ignored (test)"
      assert html =~ "Unignore Test"
    end

    test "unignore_header_for_test removes header from test ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        })

      candidate =
        ReactiveProxy.Testing.TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"headers" => "changed"},
            response_diff: "",
            headers_diff: %{
              "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
            },
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (test)"

      # Click unignore
      view
      |> element(
        ~s(button[phx-click="unignore_header_for_test"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      # Should no longer be ignored - should show the normal Ignore button
      refute html =~ "ignored (test)"
      assert html =~ "phx-click=\"ignore_single_header\""
    end

    test "ignore_header_for_tenant adds to tenant ignore list and updates UI", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      # Click "Ignore All Tests" for connection header
      view
      |> element(
        ~s(button[phx-click="ignore_header_for_tenant"][phx-value-header-name="connection"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (all tests)"
      assert html =~ "Unignore All Tests"
    end

    test "unignore_header_for_tenant removes from tenant ignore list", %{
      conn: conn,
      tenant: tenant
    } do
      # Set up tenant-level ignore
      Tenant.update(
        tenant,
        %{
          ignored_diff_patterns: %{
            "headers" => %{
              "ignored" => [%{"name" => "x-request-id"}]
            }
          }
        },
        authorize?: false
      )

      test_record =
        create_test_record(tenant, %{
          update_available: true
        })

      candidate =
        ReactiveProxy.Testing.TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"headers" => "changed"},
            response_diff: "",
            headers_diff: %{
              "x-request-id" => %{"change" => "changed", "old" => "abc", "new" => "def"}
            },
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      # Open diff modal
      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (all tests)"

      # Click unignore for tenant
      view
      |> element(
        ~s(button[phx-click="unignore_header_for_tenant"][phx-value-header-name="x-request-id"])
      )
      |> render_click()

      html = render(view)
      refute html =~ "ignored (all tests)"
      assert html =~ "phx-click=\"ignore_single_header\""
    end
  end
end
