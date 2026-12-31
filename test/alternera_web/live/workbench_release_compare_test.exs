defmodule AlterneraWeb.WorkbenchReleaseCompareTest do
  @moduledoc """
  The release comparison as a Workbench tab (`Workbench.ReleaseCompareItem`):
  what a ready release changes against what is live, a card opened to its
  steps and text diff, Open on canvas onto History, other sides in a tab of
  their own, the schemas whose pinned revision differs; and the Releases
  tab's Compare buttons.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Versions
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Schema
  alias AlterneraWeb.PipelinesLive.ReleaseContracts
  alias AlterneraWeb.WorkbenchLive

  @host "release-compare.example.test"

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup %{conn: conn} do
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
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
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

  defp create_pipeline!(ctx, name) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "#{name} #{System.unique_integer([:positive])}",
        host_pattern: "other." <> @host,
        priority: 100,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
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
    # Named by its version (`Releases.create/3` gives the next minor).
    assert is_binary(ctx.ready.version)

    assert view |> element("#{p}-meaning") |> render() =~
             "activating release #{ctx.ready.version}"

    assert has_element?(view, "#{p}-to option[selected]", "Release #{ctx.ready.version}: Next")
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
    assert has_element?(view, "#pipelines-releases-compare-selected")
  end

  test "Remove from release takes ticked pipelines out of a ready release", ctx do
    other = create_pipeline!(ctx, "Other")

    {:ok, _grown} =
      Releases.change_selection(ctx.tenant.id, ctx.ready.id, ctx.user, add: [other.id])

    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    p = "#p0-release-compare"
    assert view |> element("#{p}-count-added") |> render() =~ "1"
    assert has_element?(view, "#{p}-remove[disabled]")

    view |> element("#{p}-pipeline-#{other.id}-pick") |> render_click()
    view |> element("#{p}-remove") |> render_click()

    assert {:ok, %{selection: selection}} = Releases.get(ctx.tenant.id, ctx.ready.id, ctx.user)
    assert Map.keys(selection) == [ctx.pipeline.id]
    assert view |> element("#{p}-count-added") |> render() =~ "0"
    refute has_element?(view, "#{p}-pipeline-#{other.id}")
  end

  test "a change taken out of the release stays saved", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    card = "#p0-release-compare-pipeline-#{ctx.pipeline.id}"
    view |> element("#{card}-toggle") |> render_click()
    assert has_element?(view, "#{card}-remove-changes[disabled]")

    view |> element("#{card}-change-step-added") |> render_click()
    view |> element("#{card}-remove-changes") |> render_click()

    {:ok, saved} = Ash.get(Pipeline, ctx.pipeline.id, tenant: ctx.tenant.id, actor: ctx.user)
    assert saved.revision == ctx.pipeline.revision + 2
    assert Enum.map(saved.before, & &1["id"]) == ["keep", "added"]

    held = ctx.pipeline.revision + 1
    assert {:ok, %{selection: selection}} = Releases.get(ctx.tenant.id, ctx.ready.id, ctx.user)
    assert selection == %{saved.id => held}
    assert has_element?(view, "#{card}-revision option[selected]", "revision #{held}")

    # The release against what is saved: just the step taken out.
    render_hook(view, "open", %{"item" => "release-compare:#{ctx.ready.id}..saved"})
    view |> element("#{card}-toggle") |> render_click()
    assert has_element?(view, "#{card}-step-before-1", "added")
    refute has_element?(view, "#{card}-step-before-0")
  end

  test "a card's revision is chosen, or the pipeline taken out", ctx do
    other = create_pipeline!(ctx, "Other")

    {:ok, _grown} =
      Releases.change_selection(ctx.tenant.id, ctx.ready.id, ctx.user, add: [other.id])

    latest =
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{priority: 7}, tenant: ctx.tenant.id, actor: ctx.user)
      |> Ash.update!(tenant: ctx.tenant.id)

    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    card = "#p0-release-compare-pipeline-#{ctx.pipeline.id}"

    view
    |> form("#{card}-pin", %{revision: to_string(latest.revision)})
    |> render_change()

    assert {:ok, %{selection: %{} = selection}} =
             Releases.get(ctx.tenant.id, ctx.ready.id, ctx.user)

    assert selection[ctx.pipeline.id] == latest.revision

    view
    |> form("#p0-release-compare-pipeline-#{other.id}-pin", %{revision: "none"})
    |> render_change()

    assert {:ok, %{selection: selection}} = Releases.get(ctx.tenant.id, ctx.ready.id, ctx.user)
    refute Map.has_key?(selection, other.id)
  end

  test "Tick all picks every card the release holds", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})

    view |> element("#p0-release-compare-pick-all") |> render_click()
    assert view |> element("#p0-release-compare-remove") |> render() =~ "(1)"
    view |> element("#p0-release-compare-pick-all") |> render_click()
    assert view |> element("#p0-release-compare-remove") |> render() =~ "(0)"
  end

  test "Not released ticks all at once and compares with the side chosen", ctx do
    other = create_pipeline!(ctx, "Other")
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")

    view
    |> element("#pipelines-releases-form")
    |> render_change(%{"_target" => ["all"], "all" => "", "pipeline_ids" => []})

    assert view |> element("#pipelines-releases-create") |> render() =~ "(0)"

    view
    |> element("#pipelines-releases-form")
    |> render_change(%{"_target" => ["all"], "all" => "true"})

    assert view |> element("#pipelines-releases-create") |> render() =~ "(2)"

    view
    |> element("#pipelines-releases-form")
    |> render_change(%{
      "_target" => ["compare_with"],
      "pipeline_ids" => [other.id],
      "compare_with" => ctx.ready.id
    })

    view |> element("#pipelines-releases-compare-selected") |> render_click()
    assert has_element?(view, "#pipelines-releases-compare-with option[selected]", "Next")
  end

  test "Add to release pins the ticked pipelines in a ready release", ctx do
    other = create_pipeline!(ctx, "Other")
    {:ok, view, _html} = live(ctx.conn, ~p"/pipelines?pipelines_tab=releases")

    view
    |> form("#pipelines-releases-form", %{pipeline_ids: [other.id], add_to: ctx.ready.id})
    |> render_change()

    view |> element("#pipelines-releases-add") |> render_click()

    assert {:ok, %{selection: selection}} = Releases.get(ctx.tenant.id, ctx.ready.id, ctx.user)
    assert Map.has_key?(selection, other.id)
  end

  test "the ticked pipelines against what is live", ctx do
    view = mount_workbench(ctx.conn)
    key = "release-compare:live..pick:#{ctx.pipeline.id}"
    render_hook(view, "open", %{"item" => key})

    p = "#p0-release-compare"
    assert key in tab_keys(view)
    assert view |> element("#{p}-count-changed") |> render() =~ "1"
    assert has_element?(view, "#{p}-meaning", "releasing the selected pipeline")
    assert has_element?(view, "#{p}-to option[selected]", "Selected (1)")
  end

  test "schemas whose pinned revision differs are listed, with a text diff", ctx do
    {:ok, schema} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "shop/Order", body: %{"type" => "object"}},
        tenant: ctx.tenant.id,
        authorize?: false
      )

    {:ok, pinned} = Releases.create(ctx.tenant.id, ctx.user, name: "With the schema")

    {:ok, _schema} =
      Schema.update(schema, %{body: %{"type" => "object", "required" => ["id"]}},
        tenant: ctx.tenant.id,
        authorize?: false
      )

    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:#{ctx.ready.id}..#{pinned.id}"})

    p = "#p0-release-compare"
    row = "[id^='p0-release-compare-contract-schema-shop-Order-']"
    assert has_element?(view, row, "added")
    refute has_element?(view, "#{p}-contracts-none")

    render_hook(view, "open", %{"item" => "release-compare:#{pinned.id}..saved"})
    assert has_element?(view, row, "revision 1 → 2")

    view |> element("#{row} button[phx-click='contract_text']") |> render_click()
    assert has_element?(view, "#{row} [data-diff-line='added']")
  end

  test "a release that pinned no schemas has nothing to compare by", ctx do
    Alternera.Repo.query!(
      "UPDATE pipeline_releases SET pinned_schemas = NULL, pinned_definitions = NULL WHERE id = $1",
      [Ecto.UUID.dump!(ctx.ready.id)]
    )

    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:#{ctx.ready.id}..saved"})

    assert has_element?(view, "#p0-release-compare-contracts-unpinned-from")
    refute has_element?(view, "#p0-release-compare-contracts-none")
    refute has_element?(view, "[id^='p0-release-compare-contract-schema-']")
  end

  test "a revision that cannot be read has no text diff", ctx do
    entry = %{kind: :schema, key: "gone/Thing", from_revision: 1, to_revision: 2}

    ExUnit.CaptureLog.capture_log(fn ->
      assert ReleaseContracts.text(ctx.tenant.id, entry) == :error
    end)
  end

  defp api!(ctx, name, version) do
    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          namespace: String.downcase(name),
          hosts: [@host],
          base_path: "/" <> String.downcase(name),
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => name, "version" => "1"},
            "paths" => %{}
          }
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    make_active!(ctx, definition, version)
  end

  defp make_active!(ctx, definition, version) do
    opts = [actor: ctx.user, tenant: ctx.tenant.id]
    {:ok, _release} = Versions.release(ctx.tenant.id, definition.id, version, actor: ctx.user)
    {:ok, definition} = Ash.get(ApiDefinition, definition.id, opts)
    {:ok, definition} = ApiDefinition.make_active(definition, version, opts)
    definition
  end

  test "API versions that differ between two sides are listed", ctx do
    orders = api!(ctx, "Orders", "3.0.0")
    billing = api!(ctx, "Billing", "1.2.0")
    {:ok, with_apis} = Releases.create(ctx.tenant.id, ctx.user, name: "With APIs")
    assert with_apis.api_versions == %{orders.id => "3.0.0", billing.id => "1.2.0"}

    view = mount_workbench(ctx.conn)
    p = "#p0-release-compare"

    # From a release that used none: both added.
    render_hook(view, "open", %{"item" => "release-compare:#{ctx.ready.id}..#{with_apis.id}"})
    assert has_element?(view, "#{p}-api-version-#{orders.id}[data-status='added']", "3.0.0")
    assert has_element?(view, "#{p}-api-version-#{billing.id}[data-status='added']", "1.2.0")

    # Saved takes the Active versions: Orders moved on, Billing did not.
    {:ok, orders} =
      ApiDefinition.update(orders, %{base_path: "/orders2"},
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    make_active!(ctx, orders, "3.1.0")
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:#{with_apis.id}..saved"})

    assert has_element?(
             view,
             "#{p}-api-version-#{orders.id}[data-status='changed']",
             "3.0.0 → 3.1.0"
           )

    refute has_element?(view, "#{p}-api-version-#{billing.id}")
    refute has_element?(view, "#{p}-api-versions-none")

    # Back to a release that used none: both removed.
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:#{with_apis.id}..#{ctx.ready.id}"})
    assert has_element?(view, "#{p}-api-version-#{billing.id}[data-status='removed']", "1.2.0")
  end

  test "the same API versions on both sides say so", ctx do
    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:live..#{ctx.ready.id}"})
    assert has_element?(view, "#p0-release-compare-api-versions-none")
  end

  test "a release that recorded no API versions has nothing to compare by", ctx do
    api!(ctx, "Orders", "3.0.0")

    Alternera.Repo.query!(
      "UPDATE pipeline_releases SET api_versions = NULL WHERE id = $1",
      [Ecto.UUID.dump!(ctx.ready.id)]
    )

    view = mount_workbench(ctx.conn)
    render_hook(view, "open", %{"item" => "release-compare:#{ctx.ready.id}..saved"})

    assert has_element?(view, "#p0-release-compare-api-versions-unrecorded-from")
    refute has_element?(view, "#p0-release-compare-api-versions-none")
    refute has_element?(view, "[id^='p0-release-compare-api-version-']")
  end

  test "the page compares, and other sides take its place", ctx do
    key = "release-compare:live..#{ctx.ready.id}"
    {:ok, view, _html} = live(ctx.conn, AlterneraWeb.Workbench.item_path(key))
    assert has_element?(view, "#page-release-compare-host-0", ctx.pipeline.name)

    view |> element("#page-release-compare-pipeline-#{ctx.pipeline.id}-toggle") |> render_click()
    assert has_element?(view, "#page-release-compare-pipeline-#{ctx.pipeline.id}-details")

    view |> element("#workbench-release-compare-swap-page") |> render_click()

    assert_redirect(
      view,
      AlterneraWeb.Workbench.item_path("release-compare:#{ctx.ready.id}..live", ctx.tenant.id)
    )
  end
end
