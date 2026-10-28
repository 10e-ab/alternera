defmodule AlterneraProxyWeb.TestsLiveCompileOptionsTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestsStorage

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

  # The compile runs in a Task spawned by the LiveView; poll storage until the
  # compiled version lands (or fail after ~5s).
  defp wait_for_version_details(tenant_id, test_type, attempts \\ 100) do
    case TestsStorage.list_version_details_by_type(tenant_id, test_type) do
      {:ok, [_ | _] = details} ->
        details

      _ when attempts > 0 ->
        Process.sleep(50)
        wait_for_version_details(tenant_id, test_type, attempts - 1)

      other ->
        flunk("compiled version never appeared, last result: #{inspect(other)}")
    end
  end

  # Poll the rendered view until the given function returns truthy (lets the
  # LiveView process the async :compilation_complete message).
  defp wait_for_render(view, fun, attempts \\ 100) do
    html = render(view)

    cond do
      fun.(html) -> html
      attempts > 0 -> Process.sleep(50) && wait_for_render(view, fun, attempts - 1)
      true -> flunk("condition never became true, last html omitted (use fun to debug)")
    end
  end

  describe "compile options modal" do
    test "Compile Mocks opens the options modal instead of compiling", %{
      conn: conn,
      tenant: tenant
    } do
      test_record = create_test_record(tenant)

      {:ok, view, _html} = live(conn, "/tests")

      refute has_element?(view, "#compile-options-modal")

      view |> element("#compile-mocks-button") |> render_click()

      assert has_element?(view, "#compile-options-modal")
      assert has_element?(view, "#compile-options-form")
      assert has_element?(view, "#compile_name")
      assert has_element?(view, "#compile_include_disabled")
      assert has_element?(view, "#compile_static")
      assert has_element?(view, "#compile-scope-all")
      assert has_element?(view, "#compile-scope-selected")
      assert has_element?(view, "#compile-options-submit")
      assert has_element?(view, "#compile-options-cancel")

      # No version was compiled just by opening the modal
      assert {:ok, []} = TestsStorage.list_version_details_by_type(tenant.id, :mock)

      # The test list only renders in "Selected tests" scope
      refute has_element?(view, "#compile-test-list")

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_change()

      assert has_element?(view, "#compile-test-list")
      assert has_element?(view, "#compile-test-filter")
      assert has_element?(view, "#compile-test-checkbox-#{test_record.id}")

      # Cancel closes the modal
      view |> element("#compile-options-cancel") |> render_click()
      refute has_element?(view, "#compile-options-modal")
    end

    test "compiling with a name and include_disabled unchecked stores the metadata", %{
      conn: conn,
      tenant: tenant
    } do
      create_test_record(tenant, %{name: "Enabled Mock", enabled: true})
      create_test_record(tenant, %{name: "Disabled Mock", enabled: false})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form",
        compile: %{
          "name" => "release-candidate",
          "include_disabled" => "false",
          "scope" => "all"
        }
      )
      |> render_submit()

      # Modal closes on submit
      refute has_element?(view, "#compile-options-modal")

      details = wait_for_version_details(tenant.id, :mock)

      assert [%{name: "release-candidate", include_disabled: false, tests_count: 1}] = details

      # The MOCK version dropdown shows the name once the LiveView processed
      # completion; the spy dropdown is unaffected
      wait_for_render(view, &(&1 =~ "release-candidate"))
      assert has_element?(view, "#version-select-mock option", "Version 1 — release-candidate")
      refute has_element?(view, "#version-select-spy option", "Version 1 — release-candidate")
    end

    test "selected-tests scope compiles only the chosen test", %{conn: conn, tenant: tenant} do
      chosen = create_test_record(tenant, %{name: "Chosen Mock"})
      _other = create_test_record(tenant, %{name: "Other Mock"})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_change()

      # Default is NOTHING selected: submit is blocked until the user picks
      assert has_element?(view, "#compile-selection-empty-warning")
      assert has_element?(view, "#compile-options-submit[disabled]")
      refute has_element?(view, "#compile-test-checkbox-#{chosen.id}[checked]")

      # Pick exactly one test
      view |> element("#compile-test-checkbox-#{chosen.id}") |> render_click()
      refute has_element?(view, "#compile-selection-empty-warning")

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_submit()

      details = wait_for_version_details(tenant.id, :mock)

      assert [%{tests_count: 1, include_disabled: true, name: nil}] = details
    end

    test "filter narrows the visible list; select all acts on visible tests and keeps hidden selections",
         %{conn: conn, tenant: tenant} do
      alpha_one = create_test_record(tenant, %{name: "Alpha One"})
      alpha_two = create_test_record(tenant, %{name: "Alpha Two"})
      hidden_keeper = create_test_record(tenant, %{name: "Hidden Keeper"})
      gamma_other = create_test_record(tenant, %{name: "Gamma Other"})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_change()

      # Without a filter, the buttons read "Select all" / "Select none"
      assert has_element?(view, "#compile-select-all", "Select all")
      assert has_element?(view, "#compile-select-none", "Select none")

      # Nothing is selected by default; select the test the filter will hide
      assert render(view) =~ "0 of 4 selected"
      view |> element("#compile-test-checkbox-#{hidden_keeper.id}") |> render_click()

      # Filter to "alpha": only the two Alpha tests are visible
      html =
        view
        |> form("#compile-options-form", compile: %{"test_filter" => "alpha"})
        |> render_change()

      assert has_element?(view, "#compile-test-checkbox-#{alpha_one.id}")
      assert has_element?(view, "#compile-test-checkbox-#{alpha_two.id}")
      refute has_element?(view, "#compile-test-checkbox-#{hidden_keeper.id}")
      refute has_element?(view, "#compile-test-checkbox-#{gamma_other.id}")
      assert html =~ "1 of 4 selected"
      assert has_element?(view, "#compile-test-filter-count", "showing 2 of 4")

      # With a filter hiding tests, the button labels flip to the
      # filtered wording (same ids, same visible-only behavior)
      assert has_element?(view, "#compile-select-all", "Select filtered")
      assert has_element?(view, "#compile-select-none", "Deselect filtered")

      # Select all acts only on the visible (filtered) tests; the hidden
      # Hidden Keeper selection is retained and Gamma Other stays unselected
      view |> element("#compile-select-all") |> render_click()
      assert render(view) =~ "3 of 4 selected"

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_submit()

      details = wait_for_version_details(tenant.id, :mock)

      assert [%{tests_count: 3}] = details
    end

    test "filter matches label keys and values, and labeled tests compile when selected",
         %{conn: conn, tenant: tenant} do
      labeled = create_test_record(tenant, %{name: "Checkout Mock", labels: %{"env" => "prod"}})
      other = create_test_record(tenant, %{name: "Other Mock"})

      many_labels = %{
        "api" => "v1",
        "host" => "example.com",
        "method" => "GET",
        "resource" => "users"
      }

      _busy = create_test_record(tenant, %{name: "Busy Mock", labels: many_labels})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_change()

      # The name is the row: always visible even on label-heavy tests
      html = render(view)
      assert html =~ "Checkout Mock"
      assert html =~ "Busy Mock"

      # Labels are a secondary hint: at most 2 badges, then a muted "+N".
      # ("method: GET" sorts third so it is not rendered as a badge — only in
      # the row title attribute.)
      assert html =~ "env: prod"
      assert html =~ "+2"
      refute has_element?(view, "#compile-test-list span", "method: GET")

      # The full label set is available via the row's title tooltip
      assert has_element?(
               view,
               ~s{label[title="api: v1, host: example.com, method: GET, resource: users"]}
             )

      # Filter by label VALUE: the labeled test's name does not contain "prod"
      view
      |> form("#compile-options-form", compile: %{"test_filter" => "prod"})
      |> render_change()

      assert has_element?(view, "#compile-test-checkbox-#{labeled.id}")
      refute has_element?(view, "#compile-test-checkbox-#{other.id}")

      # Filter by label KEY
      view
      |> form("#compile-options-form", compile: %{"test_filter" => "env"})
      |> render_change()

      assert has_element?(view, "#compile-test-checkbox-#{labeled.id}")
      refute has_element?(view, "#compile-test-checkbox-#{other.id}")

      # Select the filtered (labeled) test and compile only it
      view |> element("#compile-select-all") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"scope" => "selected"})
      |> render_submit()

      details = wait_for_version_details(tenant.id, :mock)

      assert [%{tests_count: 1}] = details
    end

    test "static compiles drop disabled tests and mark the version in the dropdown", %{
      conn: conn,
      tenant: tenant
    } do
      create_test_record(tenant, %{name: "Enabled Mock", enabled: true})
      create_test_record(tenant, %{name: "Disabled Mock", enabled: false})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form",
        compile: %{
          "name" => "static-build",
          # Static mode wins over include_disabled
          "include_disabled" => "true",
          "static" => "true",
          "scope" => "all"
        }
      )
      |> render_submit()

      details = wait_for_version_details(tenant.id, :mock)

      assert [
               %{
                 name: "static-build",
                 runtime_toggling: false,
                 include_disabled: false,
                 tests_count: 1
               }
             ] = details

      wait_for_render(view, &(&1 =~ "static-build"))

      assert has_element?(
               view,
               "#version-select-mock option",
               "Version 1 — static-build (static)"
             )
    end

    test "toggling a test warns while a static version is active", %{conn: conn, tenant: tenant} do
      test_record = create_test_record(tenant, %{name: "Toggle Me", enabled: true})

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"static" => "true", "scope" => "all"})
      |> render_submit()

      wait_for_version_details(tenant.id, :mock)
      wait_for_render(view, &(&1 =~ "Version 1"))

      # Activate the static version
      view |> form("#version-selector-form-mock", %{"version" => "1"}) |> render_change()
      view |> element("#activate-version-mock") |> render_click()
      assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant.id, :mock)

      # Toggling now warns: the active compiled version ignores the change.
      # Notifications are pushed to the client, never rendered server-side.
      {:ok, table_view, _html} = live(conn, "/tests?tests_view=table")

      table_view
      |> element("#test-status-toggle-#{test_record.id}")
      |> render_click()

      # Force a round-trip so the tab's notify message reaches the parent
      render(table_view)

      assert_push_event(table_view, "notification", %{type: "warning", message: message})
      assert message =~ "static"
      assert message =~ "recompile"
    end

    test "activating one type keeps the other type's pending dropdown selection", %{
      conn: conn,
      tenant: tenant
    } do
      create_test_record(tenant, %{name: "Mock One"})

      create_test_record(tenant, %{
        name: "Spy One",
        type: :spy,
        assertions: %{"body" => %{"expected" => "ok"}}
      })

      {:ok, view, _html} = live(conn, "/tests")

      view |> element("#compile-mocks-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"name" => "mock-v1", "scope" => "all"})
      |> render_submit()

      # Wait for the LiveView (not just storage) to process :compilation_complete —
      # the compile buttons stay disabled until it does
      wait_for_version_details(tenant.id, :mock)
      wait_for_render(view, &(&1 =~ "mock-v1"))

      view |> element("#compile-spies-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"name" => "spy-v1", "scope" => "all"})
      |> render_submit()

      wait_for_version_details(tenant.id, :spy)
      wait_for_render(view, &(&1 =~ "mock-v1" && &1 =~ "spy-v1"))

      # Change BOTH dropdowns without activating either
      view |> form("#version-selector-form-mock", %{"version" => "1"}) |> render_change()
      view |> form("#version-selector-form-spy", %{"version" => "1"}) |> render_change()

      # Activate only the mock version
      view |> element("#activate-version-mock") |> render_click()

      assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant.id, :mock)
      assert {:ok, nil} = TestsStorage.get_active_version_by_type(tenant.id, :spy)

      # The spy dropdown must keep its pending v1 selection instead of
      # reverting to "None (Interpreted)"
      assert has_element?(view, "#version-select-spy option[selected]", "Version 1")
      refute has_element?(view, "#version-select-spy option[selected]", "None (Interpreted)")

      # The preserved selection activates as-is
      view |> element("#activate-version-spy") |> render_click()
      assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant.id, :spy)
    end

    test "spies compile into their own dropdown and activate independently of mocks", %{
      conn: conn,
      tenant: tenant
    } do
      create_test_record(tenant, %{
        name: "Spy One",
        type: :spy,
        assertions: %{"body" => %{"expected" => "ok"}}
      })

      {:ok, view, _html} = live(conn, "/tests")

      # The panel has one selector per test type
      assert has_element?(view, "#version-select-mock")
      assert has_element?(view, "#version-select-spy")

      view |> element("#compile-spies-button") |> render_click()

      view
      |> form("#compile-options-form", compile: %{"name" => "spy-v1", "scope" => "all"})
      |> render_submit()

      assert [%{name: "spy-v1", tests_count: 1}] = wait_for_version_details(tenant.id, :spy)

      # The SPY dropdown lists the new version with its name; mocks do not
      wait_for_render(view, &(&1 =~ "spy-v1"))
      assert has_element?(view, "#version-select-spy option", "Version 1 — spy-v1")
      refute has_element?(view, "#version-select-mock option", "Version 1 — spy-v1")

      # Select the spy version, then activate it
      view |> form("#version-selector-form-spy", %{"version" => "1"}) |> render_change()
      view |> element("#activate-version-spy") |> render_click()

      assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant.id, :spy)
      # Mock activation is untouched
      assert {:ok, nil} = TestsStorage.get_active_version_by_type(tenant.id, :mock)
    end
  end
end
