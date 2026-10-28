defmodule AlterneraProxyWeb.PipelinesLive.BodyStepsBadgeTest do
  @moduledoc """
  The pipelines list's body steps badge (spec 064): while the tenant has
  body transformations off, a pipeline with a step that holds a body is
  marked with what its Over the limit makes of that — its body steps
  fail (Refuse) or are skipped (Bypass) — in the table and in the tree.
  """

  # async: false — the list reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  @body_step %{
    "id" => "append",
    "plugin" => "transform",
    "settings" => %{"actions" => [%{"action" => "append", "value" => "!"}]}
  }
  @head_step %{
    "id" => "tag",
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
  }

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        name: "Body Steps Badge #{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })

    user = create_user(%{name: "Ada", current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant}
  end

  defp create_pipeline(user, tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Badge Pipeline #{System.unique_integer([:positive])}",
          host_pattern: "badge.example.com"
        },
        attrs
      )
    )
    |> Ash.create!(actor: user)
  end

  defp pipelines(ctx) do
    %{
      refuse: create_pipeline(ctx.user, ctx.tenant, %{before: [@body_step]}),
      bypass: create_pipeline(ctx.user, ctx.tenant, %{after: [@body_step], over_limit: "bypass"}),
      head: create_pipeline(ctx.user, ctx.tenant, %{before: [@head_step]})
    }
  end

  test "the table marks Refuse and Bypass while transformations are off", ctx do
    %{refuse: refuse, bypass: bypass, head: head} = pipelines(ctx)
    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")

    assert has_element?(
             view,
             "#pipeline-body-steps-#{refuse.id}[data-body-steps='refuse']",
             "Body steps fail"
           )

    assert has_element?(
             view,
             "#pipeline-body-steps-#{bypass.id}[data-body-steps='bypass']",
             "Body steps skipped"
           )

    assert view |> element("#pipeline-body-steps-#{refuse.id}") |> render() =~
             "Body transformations are off for this tenant"

    refute has_element?(view, "#pipeline-body-steps-#{head.id}")
  end

  test "the tree's leaves carry the same badges", ctx do
    %{refuse: refuse, bypass: bypass, head: head} = pipelines(ctx)
    {:ok, view, _html} = live(ctx.conn, "/pipelines")
    view |> element("button[data-tree-node='group']") |> render_click()

    assert has_element?(
             view,
             "#pipeline-tree-body-steps-#{refuse.id}[data-body-steps='refuse']",
             "Body steps fail"
           )

    assert has_element?(
             view,
             "#pipeline-tree-body-steps-#{bypass.id}[data-body-steps='bypass']",
             "Body steps skipped"
           )

    refute has_element?(view, "#pipeline-tree-body-steps-#{head.id}")
  end

  test "no badge while transformations are on", ctx do
    %{refuse: refuse, bypass: bypass} = pipelines(ctx)

    # The cache entry is what the list reads; written after the pipelines.
    update_tenant_and_sync(ctx.tenant, %{body_transformations_enabled: true})

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    refute has_element?(view, "#pipeline-body-steps-#{refuse.id}")
    refute has_element?(view, "#pipeline-body-steps-#{bypass.id}")

    {:ok, view, _html} = live(ctx.conn, "/pipelines")
    view |> element("button[data-tree-node='group']") |> render_click()
    refute has_element?(view, "#pipeline-tree-body-steps-#{refuse.id}")
    refute has_element?(view, "[data-body-steps]")
  end
end
