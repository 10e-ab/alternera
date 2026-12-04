defmodule AlterneraWeb.TestsListTabTest do
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Tenant
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution
  alias Alternera.Testing.TestUpdateCandidate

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

  describe "review queue" do
    defp candidate_for(tenant, test_record, body_diff) do
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 0.95,
          diff_summary: %{"content_type" => "json"},
          response_diff: body_diff,
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    test "the toolbar counts mocks with updates under the current filter", %{
      conn: conn,
      tenant: tenant
    } do
      for _ <- 1..2 do
        t = create_test_record(tenant, %{update_available: true})
        candidate_for(tenant, t, "- a\n+ b")
      end

      create_test_record(tenant, %{update_available: false})

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ "Review 2 updates"
    end

    # The review steps through every pending candidate, so the button counts
    # those, not the mocks that hold them.
    test "the toolbar counts each pending update of a mock", %{conn: conn, tenant: tenant} do
      t = create_test_record(tenant, %{update_available: true})
      for diff <- ["- a\n+ b", "- c\n+ d", "- e\n+ f"], do: candidate_for(tenant, t, diff)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      assert render(view) =~ "Review 3 updates"

      # The three share one diff, so the panel folds them into one entry
      # and says how many it stands for.
      expand_test_row(view, t.id)

      assert view
             |> element("#test-attention-#{t.id}")
             |> render()
             |> then(&Regex.scan(~r/phx-click="view_diff"/, &1))
             |> length() == 1

      assert has_element?(
               view,
               "#test-attention-#{t.id} [id^='test-attention-alike-']",
               "3 alike"
             )
    end

    test "the tree's group badge counts each pending update", %{conn: conn, tenant: tenant} do
      t = create_test_record(tenant, %{update_available: true, labels: %{"app" => "parts"}})
      for diff <- ["- a\n+ b", "- c\n+ d"], do: candidate_for(tenant, t, diff)

      {:ok, view, _html} = live(conn, "/tests?tests_view=labels&tests_group_by=app")

      assert render(view) =~ "2 update(s) to review in this group"
    end

    # Dismiss is the one verdict that auto-advances: it means "not this one",
    # so a queued review moves straight on. Other resolutions (apply, rule)
    # still stay on the resolved candidate until the user presses Next.
    test "dismissing in a queued review advances to the next candidate", %{
      conn: conn,
      tenant: tenant
    } do
      first = create_test_record(tenant, %{name: "AAA first", update_available: true})
      second = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, first, "- a\n+ b")
      candidate_for(tenant, second, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ "Review Changes"

      # Dismissing lands on the second candidate; the first keeps its slot.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ second.name
      refute html =~ "this update was dismissed"
      refute has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      # Dismissing the last one ends the review.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    # Deliberate behavior change: a rule that settles the open candidate no
    # longer auto-advances the queue — it stays on screen in its resolved
    # state until the user presses Next.
    test "resolving a queued candidate via a rule stays on it until Next", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 2"

      # An ignore-all-body rule settles this candidate outright — the view
      # stays on its resolved state, and the item keeps its slot.
      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="all"][phx-value-test-id="#{a.id}"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ "Nothing left to review"

      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"
    end

    # Next is disabled while the LAST pending candidate is on screen; once
    # everything BEHIND is still pending, resolving the last one keeps Next
    # disabled too — the "All updates handled" panel may only appear when
    # nothing remains anywhere.
    test "Next dead-ends while anything is still pending, and only then ends the review", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      refute has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # Skip to the last pending item: nothing ahead, so Next greys out.
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2"
      assert has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # Dismissing tries to advance, finds nothing ahead and stays on the
      # dismissed state. The first candidate is still pending (behind us),
      # so Next must NOT lead to the "all handled" panel.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ "this update was dismissed"
      refute html =~ "All updates handled"
      assert has_element?(view, ~s(button[phx-click="review_next"][disabled]))

      # The disabled attribute is only a client-side hint — pushing the event
      # straight to the component must be a no-op too.
      view
      |> with_target("#tests-list-tab-mocks_spies")
      |> render_click("review_next", %{})

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ "this update was dismissed"

      # Previous is the way back to the one still pending.
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ a.name

      # Dismissing the last unsettled candidate leaves nothing to settle, so
      # the review ends right there.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    test "Next stops on items settled elsewhere and shows them settled", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      cand_b = candidate_for(tenant, b, "- c\n+ d")
      cand_c = candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 3"

      # Everything after the open candidate gets resolved elsewhere.
      for cand <- [cand_b, cand_c] do
        {:ok, _} =
          TestUpdateCandidate.dismiss_update(cand, %{dismissed_reason: "elsewhere"},
            authorize?: false,
            tenant: tenant.id
          )
      end

      # Next stops on each settled item in its own slot; each one counts as
      # settled once the walk has seen it.
      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 3 · 2 left"
      assert html =~ b.name
      assert html =~ "this update was dismissed"

      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      html = render(view)
      assert html =~ "3 of 3 · 1 left"
      assert html =~ c.name

      # Back to the one still pending; dismissing it leaves nothing to
      # settle, so the review ends.
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      assert render(view) =~ a.name
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "All updates handled"
    end

    test "a review where every candidate resolves on open never opens the modal", %{
      conn: conn,
      tenant: tenant
    } do
      covered_attrs = %{
        update_available: true,
        ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}
      }

      covered1 = create_test_record(tenant, covered_attrs)
      covered2 = create_test_record(tenant, covered_attrs)
      cand1 = candidate_for(tenant, covered1, "- a\n+ b")
      cand2 = candidate_for(tenant, covered2, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # Nothing was left to show: no review position, no diff, no end panel.
      html = render(view)
      refute html =~ "1 of 2"
      refute html =~ "2 of 2"
      refute html =~ "remaining"
      refute html =~ "All updates handled"

      # The walk still resolved both candidates and refreshed the toolbar.
      for cand <- [cand1, cand2] do
        reloaded = Ash.get!(TestUpdateCandidate, cand.id, authorize?: false, tenant: tenant.id)
        assert reloaded.dismissed_reason == "Covered by ignore rules"
      end

      refute render(view) =~ "Review 2 updates"
    end

    test "Next leaves the candidate pending", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()

      assert render(view) =~ "2 of 2"

      reloaded =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(reloaded.applied_at)
      assert is_nil(reloaded.dismissed_at)
    end

    test "Previous steps back, and is disabled on the first item", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      assert render(view) =~ ~s(phx-click="review_previous")
      assert has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "2 of 2"
      refute has_element?(view, ~s(button[phx-click="review_previous"][disabled]))

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()
      assert render(view) =~ "1 of 2"
    end

    # A settled candidate keeps its slot: Previous leads back to it, shown
    # settled, so a position means the same item to everyone in the review.
    test "Previous leads back to a settled candidate", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      # Dismissing #1 moves straight on to #2.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()

      html = render(view)
      assert html =~ "1 of 2 · 1 left"
      assert html =~ "this update was dismissed"
      refute has_element?(view, ~s(button[phx-click="dismiss_update"]))
    end

    test "the review scope is the loaded page, not the whole filter", %{
      conn: conn,
      tenant: tenant
    } do
      # 25 mocks with updates: more than one page of 20.
      for i <- 1..25 do
        t = create_test_record(tenant, %{name: "Mock #{100 + i}", update_available: true})
        candidate_for(tenant, t, "- a\n+ b")
      end

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      # The list is read on the socket after the first render.
      html = render(view)

      assert html =~ "Review 20 updates"
      refute html =~ "Review 25 updates"
    end

    test "Previous over a removed candidate steps further back, not fatal", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      gone = candidate_for(tenant, b, "- c\n+ d")
      candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      view |> element(~s(button[phx-click="review_next"])) |> render_click()
      assert render(view) =~ "3 of 3"

      # The one we would step back onto disappears from under us.
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      view |> element(~s(button[phx-click="review_previous"])) |> render_click()

      # The vanished entry is pruned as Previous walks past it.
      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ a.name
    end

    test "a candidate removed mid-queue is skipped, not fatal", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "MMM second", update_available: true})
      c = create_test_record(tenant, %{name: "ZZZ third", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      gone = candidate_for(tenant, b, "- c\n+ d")
      candidate_for(tenant, c, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()
      assert render(view) =~ "1 of 3"

      # Something else destroys the queued candidate while the review is open.
      Ash.destroy!(gone, authorize?: false, tenant: tenant.id)

      # Dismissing advances, prunes the vanished entry on the way past and
      # lands on the last real one.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "2 of 2 · 1 left"
      assert html =~ c.name
    end

    test "closing part-way through a queue refreshes every row it touched", %{
      conn: conn,
      tenant: tenant
    } do
      a = create_test_record(tenant, %{name: "AAA first", update_available: true})
      b = create_test_record(tenant, %{name: "ZZZ second", update_available: true})
      candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # Dismiss the first (which lands on the second), then abandon the queue.
      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()
      assert render(view) =~ "2 of 2 · 1 left"

      view
      |> element(~s{button[phx-click="close_diff_modal"]:not([id$="-close-x"])})
      |> render_click()

      # The first test's row must not be left advertising an update it no longer has.
      html = render(view)
      assert html =~ "Review 1 update"
      refute html =~ "Review 2 updates"
    end

    test "resolving a single review updates the toolbar count", %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      b = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")
      candidate_for(tenant, b, "- c\n+ d")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      assert render(view) =~ "Review 2 updates"

      expand_test_row(view, a.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{a.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      assert render(view) =~ "Review 1 update"
    end

    test "dismissing in a single-candidate review keeps the modal open on the dismissed state",
         %{conn: conn, tenant: tenant} do
      a = create_test_record(tenant, %{update_available: true})
      candidate = candidate_for(tenant, a, "- a\n+ b")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      expand_test_row(view, a.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{a.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      view |> element(~s(button[phx-click="dismiss_update"])) |> render_click()

      html = render(view)
      assert html =~ "Review Changes"
      assert html =~ "this update was dismissed"
      assert html =~ "User dismissed"
      # Single-item reviews get neither the nav header nor the end panel.
      refute html =~ "All updates handled"
      refute html =~ "remaining"
      refute has_element?(view, ~s(button[phx-click="review_next"]))

      reloaded = Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)
      assert reloaded.dismissed_at != nil
    end

    test "candidates already covered by rules are pruned as the review starts", %{
      conn: conn,
      tenant: tenant
    } do
      covered =
        create_test_record(tenant, %{
          name: "AAA covered",
          update_available: true,
          ignored_diff_patterns: %{"body" => %{"ignore_all" => true}}
        })

      real1 = create_test_record(tenant, %{name: "MMM real one", update_available: true})
      real2 = create_test_record(tenant, %{name: "ZZZ real two", update_available: true})
      covered_candidate = candidate_for(tenant, covered, "- a\n+ b")
      candidate_for(tenant, real1, "- c\n+ d")
      candidate_for(tenant, real2, "- e\n+ f")

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")

      view |> element(~s(button[phx-click="review_updates"])) |> render_click()

      # The covered one never costs a step OR a queue slot — the review
      # starts on the first real one and counts only the two real ones.
      html = render(view)
      assert html =~ "1 of 2"
      assert html =~ real1.name

      resolved =
        Ash.get!(TestUpdateCandidate, covered_candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert resolved.dismissed_reason == "Covered by ignore rules"
    end
  end

  describe "per-section accept in diff modal" do
    setup %{tenant: tenant} do
      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/thing",
          status_code: 201,
          request_headers: %{"host" => "api.example.com"},
          response_headers: %{"content-type" => "application/json", "x-new" => "yes"},
          response_text_body: ~s({"name":"Bob"}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      # The exchange came back 201 where the mock records 200. Body and headers
      # are only comparable once the operator has declared the two statuses the
      # same outcome, so these per-section tests start from that answer already
      # given - the un-answered case is covered by its own test below.
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          ignored_diff_patterns: %{"status_code" => %{"allowed_status_codes" => [200, 201]}}
        })

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: exchange.id,
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "- {\"name\":\"Alice\"}\n+ {\"name\":\"Bob\"}",
            headers_diff: %{"x-new" => %{"change" => "added", "value" => "yes"}},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      %{test_record: test_record, candidate: candidate}
    end

    defp open_diff_modal(conn, test_record, candidate) do
      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()

      view
    end

    test "accepting the body keeps the modal open and leaves headers and status pending", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      view
      |> element(~s(button[phx-click="apply_body_only"]))
      |> render_click()

      html = render(view)

      # Modal is still open with the untouched sections showing.
      assert html =~ "Review Changes"
      assert html =~ "Headers Changed"
      assert html =~ "Status Code Differs"
      # The body was taken, so it no longer reports a change.
      refute html =~ "Body Changed"

      # Body written; status and headers deliberately untouched.
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Bob"})
      assert reloaded.status_code == 200
      refute Map.has_key?(reloaded.response_headers, "x-new")

      # And the candidate is NOT closed out while sections remain.
      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(candidate.applied_at)
      assert is_nil(candidate.dismissed_at)
    end

    test "the candidate is applied once every section has been accepted", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      view |> element(~s(button[phx-click="apply_body_only"])) |> render_click()
      view |> element(~s(button[phx-click="apply_status_code"])) |> render_click()
      view |> element(~s(button[phx-click="apply_headers_only"])) |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Bob"})
      assert reloaded.status_code == 201
      assert reloaded.response_headers["x-new"] == "yes"

      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert candidate.applied_at != nil
      assert is_nil(candidate.dismissed_at)

      assert render(view) =~ "Nothing left to review"
    end

    test "an unanswered status difference shows the finding alone, with no accept-all", %{
      conn: conn,
      tenant: tenant,
      candidate: candidate
    } do
      # Same fixture without the operator's answer: the statuses are still an
      # open question, so nothing below them has been compared.
      plain =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"}
        })

      moved =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: plain.id,
            exchange_id: candidate.exchange_id,
            similarity_score: 0.95,
            diff_summary: %{
              "comparison" => "status_only",
              "recorded_status" => 200,
              "observed" => %{"200" => 46, "201" => 14},
              "examined" => 60,
              "window_hours" => 24
            },
            response_diff: nil,
            headers_diff: %{},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, plain, moved)
      html = render(view)

      assert html =~ "Status Code Differs"
      assert html =~ "14 of 60 matching exchanges returned 201"
      assert html =~ "Body and headers are not compared while the statuses differ"

      # Nothing was compared below the status, so nothing below it is offered.
      refute html =~ "Body Changed"
      refute html =~ "Headers Changed"

      # And the button that copies the whole exchange onto the mock is gone -
      # it would write back exactly the body the modal refused to look at.
      refute html =~ ~s(phx-click="apply_update")

      # The two answers are both on offer.
      assert html =~ ~s(phx-click="apply_status_code")
      assert html =~ ~s(phx-click="allow_status_codes")
    end

    test "allowing both statuses records the rule and reopens comparison", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      plain =
        create_test_record(tenant, %{
          update_available: true,
          status_code: 200,
          response_text_body: ~s({"name":"Alice"}),
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"}
        })

      moved =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: plain.id,
            exchange_id: candidate.exchange_id,
            similarity_score: 0.95,
            diff_summary: %{"comparison" => "status_only"},
            headers_diff: %{},
            status_code_changed: true,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, plain, moved)

      view |> element(~s(button[phx-click="allow_status_codes"])) |> render_click()

      reloaded = Ash.get!(Test, plain.id, authorize?: false, tenant: tenant.id)

      assert get_in(reloaded.ignored_diff_patterns, ["status_code", "allowed_status_codes"]) ==
               [200, 201]

      # The mock still serves what it records - allowing is a comparison
      # decision, not a response change.
      assert reloaded.status_code == 200

      # With the question answered, the body is compared again.
      html = render(view)
      assert html =~ "Body Changed"
      refute html =~ "Body and headers are not compared while the statuses differ"

      # Unused in this test but kept explicit: the shared fixture is untouched.
      assert test_record.status_code == 200
    end

    test "a candidate resolved only by ignore rules is dismissed with a reason", %{
      conn: conn,
      tenant: tenant,
      test_record: test_record,
      candidate: candidate
    } do
      view = open_diff_modal(conn, test_record, candidate)

      # Ignore all three dimensions via the in-modal rule controls.
      view
      |> element(~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="all"]))
      |> render_click()

      view |> element(~s(button[phx-click="ignore_header_diff"])) |> render_click()
      view |> element(~s(button[phx-click="ignore_status_code_diff"])) |> render_click()

      candidate =
        Ash.get!(TestUpdateCandidate, candidate.id,
          authorize?: false,
          tenant: tenant.id
        )

      assert is_nil(candidate.applied_at), "nothing was written to the mock"
      assert candidate.dismissed_at != nil
      assert candidate.dismissed_reason == "Covered by ignore rules"

      # The mock itself is untouched.
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({"name":"Alice"})
      assert reloaded.status_code == 200
    end
  end

  describe "body ignore toggles in diff modal" do
    test "toggling Whitespace persists ignore_whitespace on the test", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant, %{update_available: true})

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "  {\n-   \"ok\": true\n+     \"ok\": true\n  }",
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

      assert render(view) =~ ~s(phx-value-ignore-type="whitespace")

      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="whitespace"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.ignored_diff_patterns["body"]["ignore_whitespace"] == true

      # Toggling again clears it
      view
      |> element(
        ~s(button[phx-click="toggle_body_ignore"][phx-value-ignore-type="whitespace"][phx-value-test-id="#{test_record.id}"])
      )
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      assert reloaded.ignored_diff_patterns["body"]["ignore_whitespace"] == false
    end
  end

  defp create_test_with_update_candidate(tenant) do
    test_record =
      create_test_record(tenant, %{
        update_available: true
      })

    # Create an update candidate with header diff
    candidate =
      TestUpdateCandidate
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

  describe "body ignore paths in the diff modal" do
    # The path input has two submit buttons: per-test and tenant-wide. The
    # tenant one carries `scope=tenant` as the form submitter so both share the
    # single input the operator typed into.
    defp create_test_with_body_candidate(tenant) do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_text_body: ~s({"name":"a","DtOk":"2026-08-25T18:42:10Z"}),
          response_content_type: "application/json"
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
            diff_summary: %{"body" => "changed"},
            response_diff: """
            - "DtOk": "2026-08-25T18:42:10Z"
            + "DtOk": "2026-08-25T18:38:22Z"
            """,
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {test_record, candidate}
    end

    defp open_body_diff(view, test_record, candidate) do
      expand_test_row(view, test_record.id)

      view
      |> element(
        ~s(button[phx-click="view_diff"][phx-value-test-id="#{test_record.id}"][phx-value-candidate-id="#{candidate.id}"])
      )
      |> render_click()
    end

    test "Ignore Path writes the rule to the test only", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
      |> render_submit()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)

      assert [%{"path" => "$.DtOk"}] =
               get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"])

      assert get_in(reloaded_tenant.ignored_diff_patterns || %{}, [
               "body",
               "ignored_field_patterns"
             ]) in [nil, []]
    end

    test "Ignore Path for all tests writes the rule to the tenant", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      assert has_element?(view, ~s(button[name="scope"][value="tenant"])),
             "the tenant-wide button must be offered to a tenant admin"

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
      |> render_submit(%{"scope" => "tenant"})

      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)
      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)

      assert [%{"path" => "$.DtOk"}] =
               get_in(reloaded_tenant.ignored_diff_patterns, ["body", "ignored_field_patterns"])

      # Tenant scope must not also pin the rule onto this one mock.
      assert get_in(reloaded.ignored_diff_patterns || %{}, ["body", "ignored_field_patterns"]) in [
               nil,
               []
             ]
    end

    test "a tenant-wide path is shown in the modal, tagged and not removable here",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      html =
        view
        |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "$.DtOk"})
        |> render_submit(%{"scope" => "tenant"})

      assert html =~ "all tests",
             "a tenant-wide path must be visible here, or the click looks like a no-op"

      # It is the tenant's rule, not this mock's: no per-test remove button for it.
      refute has_element?(
               view,
               ~s(button[phx-click="remove_body_ignore_path"][phx-value-path="$.DtOk"])
             )
    end

    test "an empty path is refused for both scopes", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = create_test_with_body_candidate(tenant)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      open_body_diff(view, test_record, candidate)

      view
      |> form(~s(form[phx-submit="add_body_ignore_path"]), %{"path" => "   "})
      |> render_submit(%{"scope" => "tenant"})

      reloaded_tenant = Ash.get!(Tenant, tenant.id, authorize?: false)

      assert get_in(reloaded_tenant.ignored_diff_patterns || %{}, [
               "body",
               "ignored_field_patterns"
             ]) in [nil, []]
    end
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
      # The skipped header row should be muted
      assert has_element?(view, ~s([data-header-row="connection"][data-muted="true"]))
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
      assert html =~ "Unignore for this test"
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
        TestUpdateCandidate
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
              # Keeps the section unresolved, so the modal stays open.
              "x-other" => %{"change" => "added", "value" => "1"}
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

      # Click "Ignore for all tests" for connection header
      view
      |> element(
        ~s(button[phx-click="ignore_header_for_tenant"][phx-value-header-name="connection"])
      )
      |> render_click()

      html = render(view)
      assert html =~ "ignored (all tests)"
      assert html =~ "Unignore for all tests"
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
        TestUpdateCandidate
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
              # Keeps the section unresolved, so the modal stays open.
              "x-other" => %{"change" => "added", "value" => "1"}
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

  describe "staleness findings and pairing explanation (032 part 2)" do
    # A body-drift finding: response_diff/headers_diff/status carry nothing,
    # everything the UI shows lives in diff_summary.
    defp drift_summary(overrides) do
      Map.merge(
        %{
          "comparison" => "body_drift",
          "recorded_paths" => 41,
          "sampled" => 50,
          "window_hours" => 24,
          "paths_added" => %{"$.customer.vat_id" => 14},
          "paths_removed" => %{"$.legacy_ref" => 50},
          "map_guarded" => []
        },
        overrides
      )
    end

    defp drift_candidate_for(tenant, test_record, summary_overrides \\ %{}) do
      TestUpdateCandidate
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          test_id: test_record.id,
          exchange_id: Uniq.UUID.uuid7(),
          similarity_score: 1.0,
          diff_summary: drift_summary(summary_overrides),
          response_diff: nil,
          headers_diff: %{},
          status_code_changed: false,
          detected_at: DateTime.utc_now()
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    defp drift_test_record(tenant) do
      create_test_record(tenant, %{
        update_available: true,
        response_content_type: "application/json",
        response_headers: %{"content-type" => "application/json"}
      })
    end

    test "a pending body-drift finding renders in the row as endpoint drift", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      {:ok, view, _html} = live(conn, "/tests?tests_view=table")
      expand_test_row(view, test_record.id)

      assert has_element?(view, "#drift-finding-#{candidate.id}")

      html = render(view)
      assert html =~ "Endpoint drift"
      assert html =~ "1 added / 1 removed"
      # Not the generic adoptable-candidate chips.
      refute html =~ "Changes:"
    end

    test "the drift review modal shows counts, window, exchange link, Dismiss — and no Accept",
         %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-review-#{candidate.id}")

      html = render(view)
      # Added and removed paths with "n of sampled" counts.
      assert html =~ "$.customer.vat_id"
      assert html =~ "14 of 50"
      assert html =~ "$.legacy_ref"
      assert html =~ "50 of 50"
      # The window the evidence was collected over.
      assert html =~ "last 24h"

      # Representative exchange link.
      assert has_element?(
               view,
               ~s(a[href="/search?exchange_id=#{candidate.exchange_id}"]) <>
                 ~s([data-workbench-open="exchange:#{candidate.exchange_id}"])
             )

      # Dismiss is offered; findings are never adoptable, so the apply-all
      # button (labeled "Update mock with all changes") must not be.
      assert has_element?(view, ~s(button[phx-click="dismiss_update"]))
      refute has_element?(view, ~s(button[phx-click="apply_update"]))
      refute html =~ "Update mock with all changes"

      # This fixture's representative exchange does not exist, so the §5.7
      # override has nothing to copy and must not be offered — but the link to
      # the evidence stays reachable (asserted above).
      refute has_element?(view, ~s(button[phx-click="apply_drift_sample"]))
      assert html =~ "aged out of retention"

      # Opening the modal must not silently resolve the finding.
      reloaded =
        Ash.get!(TestUpdateCandidate, candidate.id, authorize?: false, tenant: tenant.id)

      assert is_nil(reloaded.dismissed_at)
      assert is_nil(reloaded.applied_at)
    end

    test "a low-sample drift finding says so prominently", %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)

      candidate =
        drift_candidate_for(tenant, test_record, %{
          "sampled" => 2,
          "paths_added" => %{"$.customer.vat_id" => 2},
          "paths_removed" => %{}
        })

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-low-sample-notice")
      assert render(view) =~ "based on 2 responses"
    end

    test "the per-path ignore shortcut persists a body ignore rule on the test", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      view
      |> element(~s(button[phx-click="add_body_ignore_path"][phx-value-path="$.customer.vat_id"]))
      |> render_click()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)
      patterns = get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"]) || []

      assert Enum.any?(patterns, fn p -> p["path"] == "$.customer.vat_id" end)
    end

    test "a regular candidate with match metadata renders the pairing explanation and volatile chips",
         %{conn: conn, tenant: tenant} do
      test_record = drift_test_record(tenant)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{
              "content_type" => "json",
              "match" => %{
                "conditions" => ["method", "url", "request_body_json"],
                "query_identity" => "equal",
                "body_identity" => "json_equal",
                "dimensions" => %{"method" => 1.0, "path" => 1.0}
              },
              "volatile_paths" => ["$.data.requestId"]
            },
            response_diff: "- {\"a\":1}\n+ {\"a\":2}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#candidate-match-explanation")

      html = render(view)
      assert html =~ "method"
      assert html =~ "request_body_json"
      assert html =~ "identical query parameters"
      assert html =~ "JSON-equal request body"

      # The volatile path is pre-flagged as an ignore-shortcut chip.
      assert has_element?(view, "#volatile-path-chips")

      assert has_element?(
               view,
               ~s(#volatile-path-chips button[phx-click="add_body_ignore_path"][phx-value-path="$.data.requestId"])
             )

      # Once ignored, the path is no longer suggested.
      view
      |> element(~s(#volatile-path-chips button[phx-value-path="$.data.requestId"]))
      |> render_click()

      refute has_element?(view, "#volatile-path-chips")
    end

    test "the body diff marks lines an ignore rule covers, and skips covered volatile paths",
         %{conn: conn, tenant: tenant} do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.meta.ts"}]}
          }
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
            diff_summary: %{
              "content_type" => "json",
              "volatile_paths" => ["$.meta.ts"]
            },
            response_diff:
              Enum.join(
                [
                  "  {",
                  "    \"meta\": {",
                  "-     \"ts\": 1,",
                  "+     \"ts\": 2,",
                  "    },",
                  "-   \"price\": 10",
                  "+   \"price\": 12",
                  "  }"
                ],
                "\n"
              ),
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)
      html = render(view)

      assert html =~ ~r/line-through[^>]*>-\s+&quot;ts&quot;: 1,<span[^>]*>ignored/
      refute html =~ ~r/line-through[^>]*>-\s+&quot;price&quot;/
      refute has_element?(view, "#volatile-path-chips")

      # The one uncovered change is offered by its full path.
      assert has_element?(view, ~s(#uncovered-path-chips button[phx-value-path="$.price"]))
      refute has_element?(view, ~s(#uncovered-path-chips button[phx-value-path="$.meta.ts"]))

      view
      |> element(~s(#uncovered-path-chips button[phx-value-path="$.price"]))
      |> render_click()

      refute has_element?(view, "#uncovered-path-chips")
      assert render(view) =~ "Nothing left to review"
    end

    test "a regular candidate without match metadata renders as before", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: Uniq.UUID.uuid7(),
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "- {\"a\":1}\n+ {\"a\":2}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      view = open_diff_modal(conn, test_record, candidate)

      html = render(view)
      assert html =~ "Body Changed"
      refute has_element?(view, "#candidate-match-explanation")
      refute has_element?(view, "#volatile-path-chips")
    end
  end

  describe "Edit Test button in the review modal" do
    test "the review modal offers Edit Test and clicking it navigates to the edit page", %{
      conn: conn,
      tenant: tenant
    } do
      {test_record, candidate} = create_test_with_update_candidate(tenant)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#diff-modal-edit-test")

      view
      |> element("#diff-modal-edit-test")
      |> render_click()

      {path, _flash} = assert_redirect(view)
      assert path =~ "/tests/#{test_record.id}/edit"
    end

    test "Edit Test is present on a body-drift finding modal", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = drift_test_record(tenant)
      candidate = drift_candidate_for(tenant, test_record)

      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, "#drift-review-#{candidate.id}")
      assert has_element?(view, "#diff-modal-edit-test")
    end
  end

  describe "ignore path suggestions in the diff modal" do
    # The "Ignore Path" input completes (SuggestInput hook, `data-suggestions`)
    # from the compared bodies' JSON key-paths: changed ones first,
    # already-ignored ones left out.
    defp suggestion_candidate(tenant) do
      test_record =
        create_test_record(tenant, %{
          update_available: true,
          response_content_type: "application/json",
          response_headers: %{"content-type" => "application/json"},
          response_text_body:
            ~s({"latitude":59.3,"longitude":18.0,"current":{"time":"10:00","temp":5}}),
          ignored_diff_patterns: %{
            "body" => %{"ignored_field_patterns" => [%{"path" => "$.current.temp"}]}
          }
        })

      exchange =
        Alternera.Proxy.HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://api.example.com/api/test",
          status_code: 200,
          request_headers: %{"host" => "api.example.com"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body:
            ~s({"latitude":59.3,"longitude":18.1,"current":{"time":"10:15","temp":6}}),
          response_content_type: "application/json",
          response_time_us: 1000,
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      candidate =
        TestUpdateCandidate
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            test_id: test_record.id,
            exchange_id: exchange.id,
            similarity_score: 0.95,
            diff_summary: %{"content_type" => "json"},
            response_diff: "- {}\n+ {}",
            headers_diff: %{},
            status_code_changed: false,
            detected_at: DateTime.utc_now()
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {test_record, candidate}
    end

    # The list the SuggestInput hook reads off the input.
    defp suggestions(view) do
      view
      |> element("#body-ignore-path-input")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-suggestions")
      |> case do
        [json] -> Jason.decode!(json)
        [] -> []
      end
    end

    test "offers the changed paths first and leaves out ignored ones",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      assert has_element?(view, ~s(#body-ignore-path-input[phx-hook$=".SuggestInput"]))
      assert has_element?(view, "#body-ignore-path-input-suggestions")

      # Changed paths, sorted, ahead of the unchanged ones.
      assert ["$.current.time", "$.longitude" | rest] = suggestions(view)
      assert "$.current" in rest
      assert "$.latitude" in rest

      # Already covered by the test's own rule.
      refute "$.current.temp" in suggestions(view)
    end

    test "a path added through the form drops out of the suggestions",
         %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      assert "$.longitude" in suggestions(view)

      view
      |> form("#body-ignore-path-form", %{"path" => "$.longitude"})
      |> render_submit()

      reloaded = Ash.get!(Test, test_record.id, authorize?: false, tenant: tenant.id)

      assert "$.longitude" in Enum.map(
               get_in(reloaded.ignored_diff_patterns, ["body", "ignored_field_patterns"]),
               & &1["path"]
             )

      refute "$.longitude" in suggestions(view)
      assert "$.current.time" in suggestions(view)
    end

    test "a tenant-wide path is not offered either", %{conn: conn, tenant: tenant} do
      {test_record, candidate} = suggestion_candidate(tenant)
      view = open_diff_modal(conn, test_record, candidate)

      view
      |> form("#body-ignore-path-form", %{"path" => "$.current"})
      |> render_submit(%{"scope" => "tenant"})

      refute "$.current" in suggestions(view)
      refute "$.current.time" in suggestions(view)
      assert "$.longitude" in suggestions(view)
    end
  end
end
