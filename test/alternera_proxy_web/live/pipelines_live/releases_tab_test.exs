defmodule AlterneraProxyWeb.PipelinesLive.ReleasesTabTest do
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Tab #{System.unique_integer([:positive])}",
          host_pattern: "releases-tab.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    %{conn: log_in_user(conn, user), tenant: tenant, user: user, pipeline: pipeline}
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/pipelines?pipelines_tab=releases")
    view
  end

  test "turning control on, saving and releasing", ctx do
    view = open(ctx.conn)

    view |> element("#pipelines-releases-control") |> render_click()
    assert has_element?(view, "#pipelines-releases-new-token")
    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    view = open(ctx.conn)
    assert has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")

    view
    |> form("#pipelines-releases-form", %{name: "First"})
    |> render_submit(%{"pipeline_ids" => [ctx.pipeline.id]})

    refute has_element?(view, "#pipelines-releases-row-#{ctx.pipeline.id}")
    assert {:ok, []} = Releases.unreleased(ctx.tenant.id, ctx.user)
  end

  test "the list marks a pipeline saved since the release", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    refute has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{priority: 5}, tenant: ctx.tenant.id, actor: ctx.user)
    |> Ash.update!(tenant: ctx.tenant.id)

    {:ok, view, _html} = live(ctx.conn, "/pipelines?pipelines_view=table")
    assert has_element?(view, "#pipeline-not-released-#{ctx.pipeline.id}")
  end

  test "a new token is shown once", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    view = open(ctx.conn)

    view |> element("#pipelines-releases-new-token") |> render_click()
    assert has_element?(view, "#pipelines-releases-token-code")

    refute has_element?(open(ctx.conn), "#pipelines-releases-token-code")
  end
end
