defmodule ReactiveProxyWeb.TestsNodeBulkActionsTest do
  @moduledoc """
  Coverage for the tree-view node-level bulk actions on the Tests page:
  enable/disable/delete all tests under a group node, including the
  already-in-state guard branches and the partial-failure error reporting.

  async: false — the bulk actions run in an unsupervised Task, which only
  reaches the DB when the sandbox is in shared mode.
  """

  use ReactiveProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.Test, as: TestRecord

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

  defp click_node_action(view, event) do
    view
    |> element("button[phx-click='#{event}'][phx-value-path='0']")
    |> render_click()
  end

  test "node enable-all enables every test in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_enable_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Enabled 2 tests"

    assert {:ok, %{enabled: true}} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:ok, %{enabled: true}} = reload_test(ctx.disabled_test.id, ctx.tenant.id)

    # Guard: with every test enabled, the reloaded tree disables the button
    assert view
           |> element("button[phx-click='node_enable_tests'][phx-value-path='0']")
           |> render() =~ "disabled"
  end

  test "node disable-all disables every test in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_disable_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Disabled 2 tests"

    assert {:ok, %{enabled: false}} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:ok, %{enabled: false}} = reload_test(ctx.disabled_test.id, ctx.tenant.id)

    # Guard: with every test disabled, the reloaded tree disables the button
    assert view
           |> element("button[phx-click='node_disable_tests'][phx-value-path='0']")
           |> render() =~ "disabled"
  end

  test "node delete-all deletes every test in the group", %{conn: conn} = ctx do
    {:ok, view, _html} = live(conn, "/tests")

    click_node_action(view, "node_delete_tests")

    assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
    assert msg == "Deleted 2 tests"

    assert {:error, _} = reload_test(ctx.enabled_test.id, ctx.tenant.id)
    assert {:error, _} = reload_test(ctx.disabled_test.id, ctx.tenant.id)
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
