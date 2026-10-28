defmodule AlterneraProxyWeb.TestsLiveListChangesTest do
  @moduledoc """
  The Tests list follows other people's writes (spec 061), as the Pipelines
  list does: TestsLive hears `"tests:<tenant>"` and hands each event to the
  list component, which gathers them, reloads once, marks and pulses what
  changed on it, counts the rest in the chip, toasts a delete and
  summarises a burst. Anna's own writes from the list are not marked there.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Test

  @table "/tests?tests_view=table"
  @list "#tests-list-tab-mocks_spies"
  @wait 2_000

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Live tests #{System.unique_integer([:positive])}"})

    anna =
      create_user(%{
        email: "anna_#{System.unique_integer([:positive])}@example.com",
        name: "Anna",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    bo = create_user(%{name: "Bo"})
    create_membership(bo, tenant, "tenant_admin")

    {:ok, conn: log_in_user(conn, anna), tenant: tenant, anna: anna, bo: bo}
  end

  defp create_test(ctx, name, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          type: :mock,
          enabled: true,
          priority: 50,
          status_code: 200,
          response_text_body: "{}",
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        attrs
      ),
      actor: ctx.bo,
      tenant: ctx.tenant.id
    )
    |> Ash.create!()
  end

  defp update_as(test, actor, attrs, tenant) do
    test
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update!()
  end

  defp dot(id), do: ~s([data-change-id="#{id}"])

  test "Bo's change on the page reloads it, pulses the row and leaves a dot", ctx do
    test = create_test(ctx, "orders")
    {:ok, view, _html} = live(ctx.conn, @table)

    update_as(test, ctx.bo, %{name: "orders v2"}, ctx.tenant)

    id = test.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id, paths: []}]}, @wait)
    assert has_element?(view, ~s([data-change-row="#{id}"]), "orders v2")
    assert has_element?(view, dot(id) <> ~s([data-change-text="Changed by Bo"]))
  end

  test "a change not on the page goes to the chip; a filter change clears it", ctx do
    create_test(ctx, "alpha")
    beta = create_test(ctx, "beta")
    {:ok, view, _html} = live(ctx.conn, @table <> "&tests_name=alpha")

    update_as(beta, ctx.bo, %{priority: 60}, ctx.tenant)

    assert_eventually(fn ->
      assert has_element?(view, "#tests-off-page-toggle", "1 changed — not on this page")
    end)

    # The link keeps the list's params (view, filters, a per-tab tenant).
    assert has_element?(
             view,
             ~s(#tests-off-page-item-#{beta.id} a[href^="/tests/#{beta.id}/edit?"][href*="tests_view=table"])
           )

    view
    |> with_target(@list)
    |> render_click("update_filters", %{
      "filters" => %{"name" => "alp", "enabled" => "all", "priority" => "all"}
    })

    refute has_element?(view, "#tests-off-page")
  end

  test "in the labels tree a collapsed group stands in for its test", ctx do
    test = create_test(ctx, "orders", %{labels: %{"team" => "checkout"}})
    {:ok, view, _html} = live(ctx.conn, "/tests?tests_group_by=team")

    update_as(test, ctx.bo, %{priority: 60}, ctx.tenant)

    id = test.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id, paths: [path | _]}]}, @wait)
    assert has_element?(view, ~s([data-tree-path="#{path}"]))
  end

  test "Bo deletes a test Anna sees: the row goes and a toast says so", ctx do
    test = create_test(ctx, "doomed")
    {:ok, view, _html} = live(ctx.conn, @table)
    # The list is read on the socket after the first render; the row has to
    # be on Anna's page before Bo deletes it.
    render(view)

    Ash.destroy!(test, actor: ctx.bo, tenant: ctx.tenant.id)

    assert_push_event(
      view,
      "notification",
      %{type: "info", message: "Bo deleted 'doomed'"},
      @wait
    )

    refute has_element?(view, ~s([data-change-row="#{test.id}"]))
  end

  # The events are broadcast directly: 21 real writes can take longer than
  # the gathering window on a loaded runner, and this is about the page.
  test "a burst is one summary, no pulse", ctx do
    tests = for i <- 1..21, do: create_test(ctx, "t#{i}")
    {:ok, view, _html} = live(ctx.conn, @table)

    meta = %AlterneraProxy.Changes.Meta{
      action: :updated,
      actor_id: ctx.bo.id,
      actor_name: "Bo",
      via: :user,
      at: DateTime.utc_now()
    }

    for t <- tests,
        do:
          Phoenix.PubSub.broadcast(
            AlterneraProxy.PubSub,
            "tests:#{ctx.tenant.id}",
            {:test_changed, ctx.tenant.id, t.id, %{meta | name: t.name}}
          )

    assert_push_event(view, "notification", %{message: "21 tests changed by Bo"}, @wait)
    refute_push_event(view, "list:pulse", %{}, 100)
  end

  test "Anna's own toggle is not marked on her page, but her other tab marks it", ctx do
    test = create_test(ctx, "mine")
    {:ok, here, _html} = live(ctx.conn, @table)
    {:ok, there, _html} = live(ctx.conn, @table)

    here
    |> with_target(@list)
    |> render_click("toggle_enabled", %{"test-id" => test.id})

    id = test.id
    assert_push_event(there, "list:pulse", %{items: [%{row: ^id}]}, @wait)
    assert has_element?(there, dot(id) <> ~s|[data-change-text="Changed by you (another tab)"]|)

    refute_push_event(here, "list:pulse", %{}, 100)
    refute has_element?(here, dot(id))
  end
end
