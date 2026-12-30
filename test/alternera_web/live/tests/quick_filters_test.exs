defmodule AlterneraWeb.Tests.QuickFiltersTest do
  @moduledoc """
  The Tests list's quick filters in the sidebar: how many tests each leaves,
  in the tree and in the table, kept in the address.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import AlterneraWeb.WorkbenchHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Testing.Test
  alias Alternera.Testing.TestExecution

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    [on, off, broken] =
      for {name, enabled} <- [{"on", true}, {"off", false}, {"broken", true}] do
        Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: name,
          type: :mock,
          enabled: enabled,
          labels: %{"env" => name},
          status_code: 200,
          response_text_body: "{}",
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end

    TestExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      test_id: broken.id,
      execution_type: :mock,
      execution_result: :failure,
      match_type: :conditions
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :test, on.id)),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), on: on, off: off, broken: broken}
  end

  defp count(view, kind, n),
    do: assert(has_element?(view, "#tests-quick-#{kind} .tabular-nums", ~r/^\s*#{n}\s*$/))

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    # The first list is read after the first render.
    render(view)
    view
  end

  defp pick(view, kind) do
    view |> element("#tests-quick-#{kind}") |> render_click()
    render(view)
  end

  defp in_tree?(view, test), do: has_element?(view, "#test-tree-toggle-#{test.id}")
  defp in_table?(view, test), do: has_element?(view, "[data-row-id='#{test.id}']")
  defp in_use?(view, kind), do: has_element?(view, ~s(#tests-quick-#{kind}[aria-pressed="true"]))

  test "the tree keeps the disabled ones, with the way to them open", ctx do
    view = open(ctx.conn, "/tests?tests_group_by=env")
    count(view, "all", 3)
    count(view, "failing", 1)
    count(view, "disabled", 1)
    assert has_element?(view, "#tests-quick-updates[disabled]")
    refute in_tree?(view, ctx.off)

    pick(view, "disabled")
    assert in_use?(view, "disabled")
    assert in_tree?(view, ctx.off)
    refute in_tree?(view, ctx.on)

    pick(view, "all")
    refute in_tree?(view, ctx.off)
  end

  test "the table reads the narrowed page, from the address too", ctx do
    view = open(ctx.conn, "/tests?tests_view=table")
    pick(view, "failing")

    for view <- [view, open(ctx.conn, "/tests?tests_view=table&tests_show=failing")] do
      assert in_use?(view, "failing")
      assert in_table?(view, ctx.broken)
      refute in_table?(view, ctx.on)
      count(view, "all", 3)
    end

    # The tree comes up narrowed too, open down to the test.
    view |> element("button[phx-click=switch_view][phx-value-mode=labels]") |> render_click()
    render(view)
    assert in_tree?(view, ctx.broken)
    refute in_tree?(view, ctx.off)
  end

  test "a pick is kept in the address", ctx do
    view = open(ctx.conn, "/tests?tests_view=table")
    pick(view, "disabled")
    assert assert_patch(view) =~ "tests_show=disabled"
  end

  test "a filter that leaves nothing is taken off", ctx do
    for mode <- ["table", "labels"] do
      view = open(ctx.conn, "/tests?tests_view=#{mode}&tests_show=updates")
      assert in_use?(view, "all")
      count(view, "all", 3)
    end
  end

  test "drafts are the tests with unsaved changes", ctx do
    {:ok, editor, _html} = live_test_editor(ctx.conn, "/tests/#{ctx.on.id}/edit")
    editor |> form("#p0-test-editor-form", test: %{"name" => "Edited"}) |> render_change()

    view = open(ctx.conn, "/tests?tests_view=table")
    count(view, "drafts", 1)
    pick(view, "drafts")
    assert in_table?(view, ctx.on)
    refute in_table?(view, ctx.off)
  end

  test "switching a test on lowers Disabled, in both views", ctx do
    for {mode, left} <- [{"table", 0}, {"labels", 1}] do
      view = open(ctx.conn, "/tests?tests_view=#{mode}")

      view
      |> with_target("#tests-list-tab-mocks_spies")
      |> render_click("toggle_enabled", %{"test-id" => ctx.off.id})

      render(view)
      count(view, "disabled", left)
    end
  end

  test "only the list of tests has them", ctx do
    view = open(ctx.conn, "/tests?tests_tab=executions")
    refute has_element?(view, "#tests-quick")
    assert has_element?(view, "#sidebar-list-fold", "Tests")
  end
end
