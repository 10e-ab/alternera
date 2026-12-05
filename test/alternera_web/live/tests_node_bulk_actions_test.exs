defmodule AlterneraWeb.TestsNodeBulkActionsTest do
  @moduledoc """
  Coverage for the tree-view node-level bulk actions on the Tests page:
  enable/disable/delete all tests under a group node, including the
  already-in-state guard branches and the partial-failure error reporting.

  The bulk actions run in a `Task.start/1` of the LiveView; the Task lists
  the LiveView, and through it this test, in `$callers`, so it reaches the
  test's sandbox connection without shared mode.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Testing.Test, as: TestRecord
  alias Alternera.Testing.{TestMatcher, TestsCompiler, TestsRuntime, TestsStorage}

  @notify_timeout 5_000
  @component_id "tests-list-tab-mocks_spies"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    # Two mocks sharing a label so the default label grouping ("app" is the
    # only available key) puts them under one tree group node (path "0")
    enabled_test = create_mock(tenant, %{name: "Bulk Mock A", enabled: true})
    disabled_test = create_mock(tenant, %{name: "Bulk Mock B", enabled: false})

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     enabled_test: enabled_test,
     disabled_test: disabled_test}
  end

  defp create_mock(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      name: "Bulk Mock #{System.unique_integer([:positive])}",
      type: :mock,
      enabled: true,
      priority: 50,
      status_code: 200,
      response_text_body: ~s({"ok": true}),
      labels: %{"app" => "shop"},
      conditions: %{
        "0" => %{"type" => "method", "value" => "GET"},
        "1" => %{"type" => "path", "pattern" => "/api/bulk", "operator" => "matches"}
      }
    }

    TestRecord
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs), authorize?: false)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp reload_test(id, tenant_id) do
    Ash.get(TestRecord, id, tenant: tenant_id, authorize?: false)
  end

  # Enable all and disable all are the group's on/off switch, which sends
  # whichever the group's state calls for: enable while any test is off,
  # disable once all are on.
  defp click_node_action(view, event) when event in ["node_enable_tests", "node_disable_tests"] do
    view
    |> element("#tests-tree-node-enabled-0[phx-click='#{event}']")
    |> render_click()
  end

  defp click_node_action(view, event) do
    view
    |> element("button[phx-click='#{event}'][phx-value-path='0']")
    |> render_click()
  end

  # Turns the fixture's disabled test on, so the group's switch is on and a
  # click on it disables the whole group.
  defp enable_all!(ctx) do
    ctx.disabled_test
    |> Ash.Changeset.for_update(:update, %{enabled: true}, authorize?: false)
    |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
  end

  test "node enable-all enables every test in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_enable_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Enabled 2 tests"

    assert {:ok, %{enabled: true}} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:ok, %{enabled: true}} = reload_test(ctx.disabled_test.id, ctx.tenant.id)

    # With every test enabled, the reloaded tree shows the switch on, and a
    # click on it now disables the group.
    assert has_element?(
             view,
             "#tests-tree-node-enabled-0[aria-checked='true'][phx-click='node_disable_tests']"
           )
  end

  test "node disable-all disables every test in the group", %{conn: conn} = ctx do
    enable_all!(ctx)
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_disable_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Disabled 2 tests"

    assert {:ok, %{enabled: false}} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:ok, %{enabled: false}} = reload_test(ctx.disabled_test.id, ctx.tenant.id)

    # With every test disabled, the switch is off and enables the group.
    assert has_element?(
             view,
             "#tests-tree-node-enabled-0[aria-checked='false'][phx-click='node_enable_tests']"
           )

    refute has_element?(view, "#tests-tree-node-enabled-0[data-mixed]")
  end

  test "node delete-all deletes every test in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_delete_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Deleted 2 tests"

    assert {:error, _} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:error, _} = reload_test(ctx.disabled_test.id, ctx.tenant.id)
  end

  # What the proxy would do with the next request for this group's mocks.
  # `conditions` above are method + path; the matcher normalizes the URL, so a
  # full request map is needed rather than just the path.
  defp matcher_request(tenant) do
    %{
      method: "GET",
      url: "https://bulk.example.com/api/bulk",
      headers: %{},
      host: "bulk.example.com",
      path: "/api/bulk",
      query_string: nil,
      query_params: %{},
      scheme: "https",
      port: 443,
      client_ip: "127.0.0.1",
      tenant_id: tenant.id,
      body: ""
    }
  end

  defp proxy_would_match?(tenant) do
    match?({:ok, _, _}, TestMatcher.find_matching_test(matcher_request(tenant), tenant.id))
  end

  describe "the proxy's matcher follows the bulk action" do
    # Before this, the bulk buttons updated the DB but the matcher kept serving
    # its ETS snapshot: pausing a group left its mocks answering, and resuming
    # one left them invisible — for the whole session, or until any unrelated
    # write happened to flush the cache. Every assertion here is against the
    # matcher, not the DB, because the DB was never the part that was wrong.
    test "disable-all stops the proxy serving the group's mocks", %{conn: conn} = ctx do
      # Warm the cache the way a proxied request would, with the mock enabled.
      assert proxy_would_match?(ctx.tenant)

      enable_all!(ctx)
      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_disable_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      refute proxy_would_match?(ctx.tenant),
             "the proxy kept serving a mock the operator just disabled"
    end

    test "enable-all makes the proxy see the group's mocks again", %{conn: conn} = ctx do
      # Start from every mock disabled and the matcher having cached that.
      for t <- [ctx.enabled_test, ctx.disabled_test] do
        t
        |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
        |> Ash.update!(authorize?: false, tenant: ctx.tenant.id)
      end

      refute proxy_would_match?(ctx.tenant)

      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_enable_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      assert proxy_would_match?(ctx.tenant),
             "the proxy could not see mocks the operator just enabled"
    end

    test "delete-all stops the proxy serving the deleted mocks", %{conn: conn} = ctx do
      assert proxy_would_match?(ctx.tenant)

      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_delete_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      refute proxy_would_match?(ctx.tenant),
             "the proxy kept serving a mock that no longer exists"
    end
  end

  describe "a bulk that fails to write" do
    # The node buttons are not policy-gated, but Test's update policy allows
    # only tenant_admin/test_admin. A log_viewer's "Disable all" therefore
    # writes nothing — and the compiled runtime's enabled overlay used to be
    # flipped for every record REGARDLESS, so compiled mocks vanished from the
    # proxy while the DB (and the toast) said nothing had changed.
    test "leaves the enabled overlay alone for rows that did not write",
         %{tenant: tenant} = ctx do
      viewer =
        create_user(%{
          email: "viewer#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!"
        })

      create_membership(viewer, tenant, "log_viewer")

      Ash.update!(viewer, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

      # Overlay says enabled, as a fresh module load would leave it.
      TestsRuntime.set_test_enabled(tenant.id, ctx.enabled_test.id, true)

      conn = log_in_user(Phoenix.ConnTest.build_conn(), viewer)
      enable_all!(ctx)
      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_disable_tests")

      assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
      assert msg =~ "failed to disable"

      assert {:ok, %{enabled: true}} = reload_test(ctx.enabled_test.id, tenant.id)

      assert TestsRuntime.test_enabled?(tenant.id, ctx.enabled_test.id, true),
             "a failed write must not flip the compiled runtime's overlay"
    end
  end

  describe "side effects of the bulk action the matcher cannot see" do
    test "delete-all reclaims a file-backed mock's body file", %{conn: conn} = ctx do
      # Bodies over the inline threshold spill to disk on create; the destroy
      # hook reclaims the file only if the path was selected onto the record.
      # The tree view's select did not include it, so bulk delete leaked every
      # file-backed mock's body — silently, nothing else ever sweeps that dir.
      big =
        create_mock(ctx.tenant, %{
          name: "Bulk File Mock",
          response_text_body: String.duplicate("x", 70_000)
        })

      assert is_binary(big.response_body_file_path), "fixture must be file-backed"
      assert File.exists?(big.response_body_file_path)

      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_delete_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      refute File.exists?(big.response_body_file_path),
             "the destroy hook must see :response_body_file_path to reclaim it"
    end
  end

  describe "the compiled runtime follows the bulk action" do
    # Compiled modules consult a per-node enabled overlay and never re-read the
    # DB for a match, so a bulk that only wrote rows left them serving disabled
    # (and DELETED) mocks inline. Every test tenant above matches via the
    # interpreted fallback, which is why these needed a compiled tenant.
    defp compile_and_activate!(tenant_id, tests) do
      test_maps =
        Enum.map(tests, fn t ->
          %{
            "id" => t.id,
            "name" => t.name,
            "type" => "mock",
            "enabled" => true,
            "priority" => t.priority,
            "conditions" => t.conditions,
            "status_code" => t.status_code,
            "response_text_body" => t.response_text_body
          }
        end)

      {:ok, result} =
        TestsCompiler.compile_tests(tenant_id, test_maps, version: 1, test_type: :mock)

      :ok =
        TestsStorage.store_bytecode(
          tenant_id,
          1,
          result.module_name,
          result.bytecode,
          nil,
          result.metadata
        )

      {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :mock, 1)
      :ok
    end

    defp compiled_match?(tenant) do
      match?({:ok, _, _}, TestsRuntime.execute_mock_match(tenant.id, matcher_request(tenant)))
    end

    test "disable-all stops the compiled module serving the group", %{conn: conn} = ctx do
      compile_and_activate!(ctx.tenant.id, [ctx.enabled_test, ctx.disabled_test])
      TestsRuntime.set_test_enabled(ctx.tenant.id, ctx.disabled_test.id, false)
      assert compiled_match?(ctx.tenant), "fixture: the compiled module must match first"

      enable_all!(ctx)
      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_disable_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      refute TestsRuntime.test_enabled?(ctx.tenant.id, ctx.enabled_test.id, true)
      refute compiled_match?(ctx.tenant), "the compiled runtime kept serving a disabled mock"
    end

    test "delete-all stops the compiled module serving the deleted mocks", %{conn: conn} = ctx do
      compile_and_activate!(ctx.tenant.id, [ctx.enabled_test, ctx.disabled_test])
      TestsRuntime.set_test_enabled(ctx.tenant.id, ctx.disabled_test.id, false)
      assert compiled_match?(ctx.tenant)

      {:ok, view, _html} = live(conn, "/tests")
      click_node_action(view, "node_delete_tests")
      assert_push_event(view, "notification", %{type: "success"}, @notify_timeout)

      # The module's clauses still contain the ids; only the overlay can say no.
      refute compiled_match?(ctx.tenant), "the compiled runtime kept serving a DELETED mock"
    end
  end

  test "partial failure is reported with the failed/total counts", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/tests")

    # Drive the completion handler directly - fabricating a real partial Ash
    # bulk failure is not deterministic, but the reporting branch is
    send(
      view.pid,
      {:tests_list_node_bulk_complete, @component_id, "0", :enable, %{total: 4, errors: 1}}
    )

    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == "1 of 4 tests failed to enable"
  end
end
