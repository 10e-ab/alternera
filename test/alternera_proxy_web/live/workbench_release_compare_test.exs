defmodule AlterneraProxyWeb.WorkbenchReleaseCompareTest do
  @moduledoc """
  The release comparison as a Workbench tab (`Workbench.ReleaseCompareItem`):
  what a ready release changes against what is live, a card opened to its
  steps and text diff, Open on canvas onto History, other sides in a tab of
  their own; and the Releases tab's Compare buttons.
  """

  # async: false — release control is read from SettingsCache by the
  # LiveView process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxyWeb.WorkbenchLive

  @host "release-compare.example.test"

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Checkout #{System.unique_integer([:positive])}",
          host_pattern: @host,
          priority: 100,
          before: [rewrite("keep", %{"X-A" => "1"})],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, tenant} = Releases.turn_on(tenant, user)

    changed =
      pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{before: [rewrite("keep", %{"X-A" => "2"}), rewrite("added", %{"X-B" => "1"})]},
        tenant: tenant.id,
        actor: user
      )
      |> Ash.update!(tenant: tenant.id)

    {:ok, ready} = Releases.create(tenant.id, user, name: "Next")

    {:ok,
     conn: log_in_user(conn, user), tenant: tenant, user: user, pipeline: changed, ready: ready}
  end

  defp mount_workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    view
  end

  defp tab_keys(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#workbench-tabs [data-workbench-tab]")
    |> LazyHTML.attribute("data-workbench-tab")
  end

  test "a ready release against what is live", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    p = "#p0-release-compare"
    assert view |> element("#{p}-count-changed") |> render() =~ "1"
    assert view |> element("#{p}-meaning") |> render() =~ "activating release #{ctx.ready.number}"
    assert has_element?(view, "#{p}-host-0 [data-mark='changed']", ctx.pipeline.name)

    card = "#{p}-pipeline-#{ctx.pipeline.id}"
    refute has_element?(view, "#{card}-details")
    view |> element("#{card}-toggle") |> render_click()
    assert has_element?(view, "#{card}-step-before-0")
    assert has_element?(view, "#{card}-step-before-1", "added")

    view |> element("#{card}-text") |> render_click()
    assert has_element?(view, "#{card}-text-diff [data-diff-line='added']")

    view |> element("#{card}-canvas") |> render_click()
    assert "pipeline-flow:#{ctx.pipeline.id}" in tab_keys(view)
    assert has_element?(view, "[id$='-history-diff']")
  end

  test "other sides open a tab of their own", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    view
    |> form("#p0-release-compare-sides", %{from: "live", to: "saved"})
    |> render_change()

    assert "release-compare:live..saved" in tab_keys(view)
    assert has_element?(view, "#p0-release-compare-meaning", "releasing everything saved")
  end

  test "a side that is no release of the tenant opens nothing", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{Ash.UUID.generate()}"})

    assert tab_keys(view) == []
  end

  test "the Releases tab offers Compare on each release", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")

    assert has_element?(view, "#release-compare-#{ctx.ready.id}")
    assert has_element?(view, "#pipelines-releases-compare-saved")
  end
end
