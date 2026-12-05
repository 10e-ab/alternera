defmodule AlterneraWeb.TestsListTabTest do
  # The review queue and the diff modal's ignore rules are in
  # `AlterneraWeb.TestsListReviewTest` and `AlterneraWeb.TestsListIgnoreRulesTest`,
  # with the setup and helpers in `AlterneraWeb.TestsListTabHelpers`, so that
  # ExUnit runs the three side by side.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.TestsListTabHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.TestUpdateCandidate

  setup :setup_tests_list_tab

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

      # Shown at once, with the outcome in words.
      assert has_element?(
               view,
               "#test-recent-#{test_record.id}-execution-#{execution.id}",
               "Passed"
             )
    end

    test "collapsing test row drops the expanded content from the page", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)
      create_test_execution(tenant, test_record)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      html = render(view)
      assert html =~ "row-details"
      assert html =~ "Test Details"

      collapse_test_row(view, test_record.id)

      # A collapsed row carries no details at all: they are rendered by the
      # round trip that expands it, rather than rendered for every row and
      # hidden with display:none.
      html = render(view)
      refute html =~ "row-details"
      refute html =~ "Test Details"
    end
  end

  # The rows are mouse-only divs; a button in each is what the keyboard and a
  # screen reader reach. LiveViewTest runs no JavaScript, so what is checked
  # here is the markup the button needs: that it is there, says whether the
  # row is open, and stays out of the command palette, which lists the row.
  describe "expanding a row from the keyboard" do
    test "a table row's chevron is a button that says whether the row is open", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      toggle =
        ~s([data-row-id="#{test_record.id}"] .main-row-content > button.expand-chevron-slot[data-palette-exclude])

      assert has_element?(view, toggle <> ~s([aria-expanded="false"]), "Details")

      expand_test_row(view, test_record.id)
      assert has_element?(view, toggle <> ~s([aria-expanded="true"]))

      collapse_test_row(view, test_record.id)
      assert has_element?(view, toggle <> ~s([aria-expanded="false"]))
    end

    test "a tree row's button is named after the test, with no verb", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant, %{labels: %{"env" => "staging"}})
      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=env")
      view |> element("#tree-group-toggle-0") |> render_click()

      toggle =
        ~s([phx-value-test-id="#{test_record.id}"] > div > button[data-palette-exclude][aria-label="Test: #{test_record.name}"])

      assert has_element?(view, toggle <> ~s([aria-expanded="false"]))

      view
      |> element(~s([phx-click="toggle_tree_expand"][phx-value-test-id="#{test_record.id}"]))
      |> render_click()

      assert has_element?(view, toggle <> ~s([aria-expanded="true"]))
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

      assert has_element?(view, "#test-recent-#{test_record.id} tbody tr", "Passed")
      # The tree's panel has the table's labelled buttons.
      assert has_element?(view, "#test-details-edit-#{test_record.id}", "Edit")
      assert has_element?(view, "#test-details-delete-#{test_record.id}", "Delete")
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

  # Every patch the view has pushed so far.
  defp patches(view, acc \\ []) do
    path = assert_patch(view, 200)
    patches(view, [path | acc])
  rescue
    # assert_patch raises an ArgumentError when no patch arrives in time.
    ArgumentError -> Enum.reverse(acc)
  end

  defp open_execution_modal(conn, test_record, execution) do
    {:ok, view, _html} = live(conn, "/tests?tests_view=table")

    expand_test_row(view, test_record.id)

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
      assert html =~ "606 µs"
      assert html =~ "Execution:"
      assert html =~ "134 µs"
      assert html =~ "Total:"
      assert html =~ "740 µs"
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
      assert html =~ "80 ms"
      assert html =~ "740 µs"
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

      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"])
      )
      |> render_click()

      assert render(view) =~ "Execution Details"

      # Close modal using the Close button (not the overlay)
      view
      |> element(~s{button[phx-click="close_execution_details"]:not([id$="-close-x"])})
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
    test "a new execution of an expanded test shows in its panel", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)
      assert has_element?(view, "#test-recent-#{test_record.id}-none")

      execution = create_test_execution(tenant, test_record, %{execution_result: :success})

      # What the executions stream hands the page, then its batch flush.
      send(view.pid, {:test_execution, test_record.id, :success})
      send(view.pid, :flush_test_executions)
      # The flush hands the batch over with a send_update: one more turn.
      render(view)

      assert has_element?(view, "#test-recent-#{test_record.id}-execution-#{execution.id}")
      refute has_element?(view, "#test-recent-#{test_record.id}-none")
    end
  end

  describe "toggle_enabled" do
    test "toggling enabled updates only the target test", %{conn: conn, tenant: tenant} do
      test_a = create_test_record(tenant, %{name: "Test A", enabled: true})
      test_b = create_test_record(tenant, %{name: "Test B", enabled: true})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      assert has_element?(view, "#test-status-toggle-#{test_a.id}[aria-checked='true']")
      assert has_element?(view, "#test-status-toggle-#{test_b.id}[aria-checked='true']")

      # Switch test_a off with its switch in the On column
      view
      |> element("#test-status-toggle-#{test_a.id}")
      |> render_click()

      assert has_element?(view, "#test-status-toggle-#{test_a.id}[aria-checked='false']")
      assert has_element?(view, "#test-status-toggle-#{test_b.id}[aria-checked='true']")
    end

    test "re-enabling a disabled test updates correctly", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant, %{name: "Toggle Test", enabled: false})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      assert has_element?(view, "#test-status-toggle-#{test_record.id}[aria-checked='false']")

      view
      |> element("#test-status-toggle-#{test_record.id}")
      |> render_click()

      assert has_element?(view, "#test-status-toggle-#{test_record.id}[aria-checked='true']")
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

      assert has_element?(
               view,
               "#test-details-matches-#{test_record.id}",
               "Method = POST · Path matches /api/users"
             )
    end

    test "empty executions section shows empty state", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      assert has_element?(view, "#test-recent-#{test_record.id}-none", "No executions yet")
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
    # Spec 066: a click puts the execution in the URL too, as
    # `execution_id`, so a reload keeps it open and Back closes it.
    test "a click adds execution_id, and closing goes back", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)
      execution = create_test_execution(tenant, test_record, %{execution_result: :success})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s([phx-click="show_execution_details"][phx-value-execution-id="#{execution.id}"])
      )
      |> render_click()

      assert render(view) =~ "Execution Details"

      # The row expansion patches the URL too.
      assert Enum.any?(patches(view), &(&1 =~ "execution_id=#{execution.id}"))

      view |> element("#test-execution-details-modal") |> render_keydown(%{"key" => "Escape"})

      refute render(view) =~ "Execution Details"
      assert_push_event(view, "history:back", %{})
    end

    test "Back (the URL without execution_id) closes it", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)
      execution = create_test_execution(tenant, test_record, %{execution_result: :success})

      {:ok, view, html} = live(conn, "/tests?execution_id=#{execution.id}")
      assert html =~ "Execution Details"

      render_patch(view, "/tests")
      refute render(view) =~ "Execution Details"
    end

    test "closing one the URL opened takes execution_id out", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant)
      execution = create_test_execution(tenant, test_record, %{execution_result: :success})

      {:ok, view, _html} = live(conn, "/tests?execution_id=#{execution.id}")

      view |> element("#test-execution-details-modal") |> render_keydown(%{"key" => "Escape"})

      refute render(view) =~ "Execution Details"
      refute assert_patch(view) =~ "execution_id="
    end

    test "an unknown or another tenant's execution is refused and taken out", %{
      conn: conn,
      tenant: tenant
    } do
      other = create_tenant(%{name: "Other #{System.unique_integer([:positive])}"})
      other_execution = create_test_execution(other, create_test_record(other))
      _mine = create_test_record(tenant)

      for value <- [Ecto.UUID.generate(), other_execution.id] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            {:ok, view, _html} = live(conn, "/tests?execution_id=#{value}")

            refute render(view) =~ "Execution Details"
            refute assert_patch(view) =~ "execution_id="
          end)

        assert log =~ "execution_id=#{inspect(value)}", "#{value}: #{log}"
        assert log =~ "not readable", "#{value}: #{log}"
      end
    end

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

      {:ok, view, _html} =
        live(conn, "/tests?execution_id=#{execution.id}&return_to=%2Fmonitor")

      html = render_async(view, 5_000)

      assert html =~ "Execution Details"

      # Close the modal - should navigate to /monitor
      view
      |> element(~s{button[phx-click="close_execution_details"]:not([id$="-close-x"])})
      |> render_click()

      assert_redirect(view, "/monitor")
    end
  end

  describe "updates available indicator" do
    test "shows count badge when updates available", %{conn: conn, tenant: tenant} do
      {test_record, _candidate} = create_test_with_update_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      assert has_element?(view, "#test-attention-#{test_record.id}", "Needs attention")

      assert has_element?(
               view,
               "#test-attention-#{test_record.id} [phx-click='view_diff']",
               "Review"
             )
    end
  end

  describe "get_ignored_header_names/1" do
    alias AlterneraWeb.Tests.TestsListTab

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

  describe "whitespace rule in the diff preview" do
    test "the rendered body diff drops whitespace-only changes when the rule is on", %{
      conn: conn,
      tenant: tenant
    } do
      # A pure re-indentation: same characters, different leading whitespace.
      whitespace_only_diff =
        "  <root>\n-   <name>Ada</name>\n+       <name>Ada</name>\n  </root>"

      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/xml",
          ignored_diff_patterns: %{"body" => %{"ignore_whitespace" => true}}
        })

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "xml"},
            response_diff: whitespace_only_diff,
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)

      # Nothing to review: the whitespace rule covers the only change, so the
      # candidate resolves as it opens and the modal never sticks around.
      refute html =~ "Body Changed"

      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert candidate.dismissed_reason == "Covered by ignore rules"

      # And the checker agrees: nothing here would create an update candidate.
      assert IgnoreRuleMatcher.should_ignore_candidate?(
               test_record,
               %{
                 response_diff: whitespace_only_diff,
                 headers_diff: %{},
                 status_code_changed: false,
                 diff_summary: %{content_type: "xml"}
               }
             )
    end

    test "the rendered body diff keeps real changes when the rule is on", %{
      conn: conn,
      tenant: tenant
    } do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/xml",
          ignored_diff_patterns: %{"body" => %{"ignore_whitespace" => true}}
        })

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "xml"},
            response_diff: "-   <name>Ada</name>\n+ <name>Grace</name>",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      html = render(view)

      assert html =~ "Body Changed"
      refute html =~ "Covered by ignore rules"
      assert html =~ "Grace"
      assert html =~ "Update mock body"
    end
  end
end
