defmodule AlterneraProxyWeb.PipelinesLive.LiveListChangesTest do
  @moduledoc """
  The Pipelines list follows other people's writes (spec 061): Anna has the
  page open, Bo writes; Anna's page reloads once per gathered batch, marks
  and pulses what changed on it, counts the rest in the "not on this page"
  chip, toasts a delete, and summarises a burst. Anna's own writes from the
  page are not marked there.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  @table "/pipelines?pipelines_view=table"
  # Every wait below is on the list's gathering timer (`ListChanges`,
  # 300 ms, 1 s at most) plus one reload of the list. 2 s ran out once under
  # a full local suite; the bound only says how long a failure takes to
  # show, the page's speed is not under test here.
  @wait 5_000

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Live list #{System.unique_integer([:positive])}"})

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

  defp create_pipeline(ctx, name, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{tenant_id: ctx.tenant.id, name: name, host_pattern: "api.example.com"}, attrs),
      actor: ctx.bo
    )
    |> Ash.create!()
  end

  defp update_as(pipeline, actor, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, actor: actor)
    |> Ash.update!()
  end

  defp dot(id), do: ~s([data-change-id="#{id}"])

  test "Bo's change on the page reloads it, pulses the row and leaves a dot", ctx do
    pipeline = create_pipeline(ctx, "orders")
    {:ok, view, _html} = live(ctx.conn, @table)

    update_as(pipeline, ctx.bo, %{name: "orders v2"})

    id = pipeline.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id, paths: []}]}, @wait)

    assert has_element?(view, ~s([data-change-row="#{id}"]), "orders v2")
    assert has_element?(view, dot(id) <> ~s([data-change-text="Changed by Bo"]))
  end

  test "changes close together are one reload and one pulse", ctx do
    a = create_pipeline(ctx, "a")
    b = create_pipeline(ctx, "b")
    {:ok, view, _html} = live(ctx.conn, @table)

    update_as(a, ctx.bo, %{description: "1"})
    update_as(b, ctx.bo, %{description: "2"})

    assert_push_event(view, "list:pulse", %{items: items}, @wait)
    assert items |> Enum.map(& &1.row) |> Enum.sort() == Enum.sort([a.id, b.id])
    refute_push_event(view, "list:pulse", %{}, 600)
  end

  test "a change not on the page goes to the chip, once per record; a filter change clears it",
       ctx do
    create_pipeline(ctx, "alpha")
    beta = create_pipeline(ctx, "beta")
    {:ok, view, _html} = live(ctx.conn, @table <> "&pipelines_list_name=alpha")

    beta = update_as(beta, ctx.bo, %{description: "1"})
    update_as(beta, ctx.bo, %{description: "2"})

    assert_eventually(fn ->
      assert has_element?(view, "#pipelines-off-page-toggle", "1 changed — not on this page")
    end)

    assert has_element?(view, ~s(#pipelines-off-page-item-#{beta.id} a))
    refute_push_event(view, "list:pulse", %{}, 100)

    render_patch(view, @table <> "&pipelines_list_name=alp")
    refute has_element?(view, "#pipelines-off-page")
  end

  test "in the labels tree a collapsed group stands in for its pipeline", ctx do
    pipeline = create_pipeline(ctx, "orders", %{labels: %{"team" => "checkout"}})
    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_group_by=team")

    update_as(pipeline, ctx.bo, %{description: "theirs"})

    id = pipeline.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id, paths: [path | _]}]}, @wait)
    assert has_element?(view, ~s([data-tree-path="#{path}"]))
  end

  test "a changed pipeline in an expanded tree group shows its dot", ctx do
    pipeline = create_pipeline(ctx, "orders", %{labels: %{"team" => "checkout"}})
    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_group_by=team")

    update_as(pipeline, ctx.bo, %{description: "theirs"})

    id = pipeline.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id, paths: [path]}]}, @wait)

    render_patch(view, "/pipelines?pipelines_group_by=team&pipelines_expanded=#{path}")
    assert has_element?(view, dot(id) <> ~s([data-change-text="Changed by Bo"]))
  end

  test "a page past the end, clamped, does not empty the chip on the next patch", ctx do
    pipelines = for i <- 1..21, do: create_pipeline(ctx, "p#{String.pad_leading("#{i}", 2, "0")}")
    url = @table <> "&sort_by=name&pipelines_list_page=5"
    {:ok, view, _html} = live(ctx.conn, url)

    # Shown: page 2 (p21); p01 is on page 1.
    update_as(hd(pipelines), ctx.bo, %{description: "theirs"})

    assert_eventually(fn ->
      assert has_element?(view, "#pipelines-off-page-toggle", "1 changed")
    end)

    render_patch(view, url <> "&pipelines_filters_collapsed=true")
    assert has_element?(view, "#pipelines-off-page-toggle", "1 changed")
  end

  test "on the Executions tab the list waits, and catches up when shown again", ctx do
    pipeline = create_pipeline(ctx, "orders")
    {:ok, view, _html} = live(ctx.conn, @table <> "&pipelines_tab=executions")

    update_as(pipeline, ctx.bo, %{description: "theirs"})
    refute_push_event(view, "list:pulse", %{}, 800)

    render_patch(view, @table)

    id = pipeline.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^id}]}, @wait)
    assert has_element?(view, dot(id))
  end

  test "Bo deletes a pipeline Anna sees: the row goes and a toast says so, no flash", ctx do
    pipeline = create_pipeline(ctx, "doomed")
    {:ok, view, _html} = live(ctx.conn, @table)
    # The list is read on the socket after the first render; the row has to
    # be on Anna's page before Bo deletes it.
    render(view)

    Ash.destroy!(pipeline, actor: ctx.bo)

    assert_push_event(
      view,
      "notification",
      %{type: "info", message: "Bo deleted 'doomed'"},
      @wait
    )

    refute has_element?(view, ~s([data-change-row="#{pipeline.id}"]))
    refute render(view) =~ "Bo deleted"
  end

  # The events are broadcast directly: 21 real writes can take longer than
  # the gathering window on a loaded runner, and this is about the page.
  test "a burst is one summary, no pulse", ctx do
    pipelines = for i <- 1..21, do: create_pipeline(ctx, "p#{i}")
    {:ok, view, _html} = live(ctx.conn, @table)

    meta = %AlterneraProxy.Changes.Meta{
      action: :updated,
      actor_id: ctx.bo.id,
      actor_name: "Bo",
      via: :user,
      at: DateTime.utc_now()
    }

    for p <- pipelines,
        do:
          Phoenix.PubSub.broadcast(
            AlterneraProxy.PubSub,
            "pipelines:#{ctx.tenant.id}",
            {:pipeline_changed, ctx.tenant.id, p.id, %{meta | name: p.name}}
          )

    assert_push_event(
      view,
      "notification",
      %{message: "21 pipelines changed by Bo"},
      @wait
    )

    refute_push_event(view, "list:pulse", %{}, 100)
  end

  test "Anna's own toggle is not marked on her page, but her other tab marks it", ctx do
    pipeline = create_pipeline(ctx, "mine")
    {:ok, here, _html} = live(ctx.conn, @table)
    {:ok, there, _html} = live(ctx.conn, @table)

    render_click(here, "toggle_enabled", %{"pipeline_id" => pipeline.id})

    id = pipeline.id
    assert_push_event(there, "list:pulse", %{items: [%{row: ^id}]}, @wait)
    assert has_element?(there, dot(id) <> ~s|[data-change-text="Changed by you (another tab)"]|)

    refute_push_event(here, "list:pulse", %{}, 100)
    refute has_element?(here, dot(id))
  end

  test "a seen mark is not drawn again by the next reload", ctx do
    a = create_pipeline(ctx, "a")
    b = create_pipeline(ctx, "b")
    {:ok, view, _html} = live(ctx.conn, @table)

    update_as(a, ctx.bo, %{description: "1"})
    a_id = a.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^a_id}]}, @wait)
    assert has_element?(view, dot(a.id))

    render_hook(view, "list_change_seen", %{"id" => a.id})

    update_as(b, ctx.bo, %{description: "2"})
    b_id = b.id
    assert_push_event(view, "list:pulse", %{items: [%{row: ^b_id}]}, @wait)
    refute has_element?(view, dot(a.id))
    assert has_element?(view, dot(b.id))
  end

  describe "Refresh" do
    # Past the Ash change that broadcasts, so nothing tells the page.
    defp rename_silently(pipeline, name) do
      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(p in Pipeline, where: p.id == ^pipeline.id),
          set: [name: name]
        )
    end

    test "reads the list again and keeps the filter", ctx do
      create_pipeline(ctx, "alpha")
      beta = create_pipeline(ctx, "beta")
      gamma = create_pipeline(ctx, "gamma")
      {:ok, view, _html} = live(ctx.conn, @table <> "&pipelines_list_name=alpha")
      # The list is read on the socket after the first render.
      render(view)

      rename_silently(beta, "alpha two")
      row = ~s([data-change-row="#{beta.id}"])

      refute has_element?(view, row)

      html = view |> element("#pipelines-refresh") |> render_click()

      # The reply to the click spins; the read follows it.
      document = LazyHTML.from_fragment(html)
      assert Enum.count(LazyHTML.query(document, "#pipelines-refresh .animate-spin")) == 1

      assert has_element?(view, row, "alpha two")
      refute has_element?(view, ~s([data-change-row="#{gamma.id}"]))
      refute has_element?(view, "#pipelines-refresh .animate-spin")
    end

    test "the collapsed panel keeps Refresh and New Pipeline", ctx do
      {:ok, view, _html} = live(ctx.conn, @table <> "&pipelines_filters_collapsed=true")

      assert has_element?(view, "#pipelines-refresh")
      assert has_element?(view, "#new-pipeline-link")
      refute has_element?(view, "#pipelines-filter-form")
    end
  end
end
