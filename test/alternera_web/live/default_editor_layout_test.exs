defmodule AlterneraWeb.DefaultEditorLayoutTest do
  @moduledoc """
  The user's Default editor layout (`default_editor_layout`, Settings'
  Personal Preferences): what a pipeline and a test open in when the
  address names no layout. A layout in the address wins, and saving a new
  default drops the layouts the app carries.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_workbench: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.User
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.Test
  alias AlterneraWeb.Workbench.PipelineFlowItem
  alias AlterneraWeb.Workbench.TestEditorItem

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Layout #{System.unique_integer([:positive])}"})
    user = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Layout #{System.unique_integer([:positive])}",
          host_pattern: "layout-#{tenant.id}.example.com",
          priority: 50,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    mock =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Layout mock #{System.unique_integer([:positive])}",
        type: :mock,
        enabled: true,
        priority: 50,
        status_code: 200,
        host_pattern: "layout.example.com",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    on_exit(fn ->
      for key <- [
            Sessions.key(tenant.id, :test, mock.id),
            Sessions.key(tenant.id, :pipeline, pipeline.id)
          ],
          pid = Sessions.lookup(key) do
        DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end
    end)

    {:ok, conn: conn, user: user, pipeline: pipeline, mock: mock}
  end

  defp set_default(user, layout) do
    Ash.update!(user, %{default_editor_layout: layout},
      action: :update_preferences,
      actor: user
    )
  end

  defp open_flow(ctx, user, query \\ "") do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, user), "/pipelines/#{ctx.pipeline.id}/flow#{query}")

    view
  end

  defp open_test(ctx, user),
    do: open_workbench(log_in_user(ctx.conn, user), "test:#{ctx.mock.id}")

  defp test_layout(view),
    do: view |> element("#p0-test-layout [aria-checked='true']") |> render()

  test "not set, pipelines keep the canvas and tests Parallel", ctx do
    assert has_element?(open_flow(ctx, ctx.user), "#pipeline-flow[data-layout='canvas']")
    refute has_element?(open_flow(ctx, ctx.user), "#pipeline-flow[data-url-orientation]")
    assert test_layout(open_test(ctx, ctx.user)) =~ ~s(data-layout="parallel")
  end

  test "Horizontal and Vertical draw the canvas in that orientation", ctx do
    user = set_default(ctx.user, "vertical")

    assert has_element?(
             open_flow(ctx, user),
             "#pipeline-flow[data-layout='canvas'][data-url-orientation='vertical']"
           )

    assert test_layout(open_test(ctx, user)) =~ ~s(data-layout="vertical")
  end

  test "Parallel and Text draw the editor", ctx do
    user = set_default(ctx.user, "text")

    assert has_element?(open_flow(ctx, user), "#pipeline-flow[data-layout='text']")
    assert test_layout(open_test(ctx, user)) =~ ~s(data-layout="text")

    user = set_default(user, "parallel")

    assert has_element?(open_flow(ctx, user), "#pipeline-flow[data-layout='parallel']")
    assert test_layout(open_test(ctx, user)) =~ ~s(data-layout="parallel")
  end

  test "a layout in the address wins", ctx do
    user = set_default(ctx.user, "text")

    assert has_element?(
             open_flow(ctx, user, "?pipeline_layout=parallel"),
             "#pipeline-flow[data-layout='parallel']"
           )

    item = %{
      current_user: user,
      tenant_id: ctx.mock.tenant_id,
      page_url: "/tests?test_layout=parallel"
    }

    assert {:ok, %{layout: "parallel"}} = TestEditorItem.load(ctx.mock.id, item)
  end

  test "a new pipeline opens in it too, on the page and in a Workbench tab", ctx do
    user = set_default(ctx.user, "text")
    {:ok, view, _html} = live(log_in_user(ctx.conn, user), "/pipelines/new/flow")

    assert has_element?(view, "#pipeline-flow[data-layout='text']")
    assert has_element?(view, "#pipeline-text")

    item = %{current_user: user, tenant_id: ctx.pipeline.tenant_id, page_url: "/pipelines"}
    assert {:ok, %{layout: :text}} = PipelineFlowItem.load("new", item)

    item = %{item | page_url: "/pipelines?pipeline_layout=parallel"}
    assert {:ok, %{layout: :parallel}} = PipelineFlowItem.load("new", item)

    item = %{item | page_url: "/pipelines?pipeline_layout=vertical"}

    assert {:ok, %{layout: :canvas, url_orientation: "vertical"}} =
             PipelineFlowItem.load("new", item)
  end

  test "a Workbench tab of a pipeline opens in it, unless the page's address names one", ctx do
    user = set_default(ctx.user, "parallel")

    item = %{current_user: user, tenant_id: ctx.pipeline.tenant_id, page_url: "/pipelines"}

    assert {:ok, %{layout: :parallel}} = PipelineFlowItem.load(ctx.pipeline.id, item)

    item = %{item | current_user: set_default(user, "vertical")}

    assert {:ok, %{layout: :canvas, url_orientation: "vertical"}} =
             PipelineFlowItem.load(ctx.pipeline.id, item)

    item = %{item | page_url: "/pipelines?pipeline_layout=text"}
    assert {:ok, %{layout: :text}} = PipelineFlowItem.load(ctx.pipeline.id, item)
  end

  test "a probe, which has no canvas, opens in Parallel", ctx do
    set_feature_flag(:probes_enabled, true)
    user = set_default(ctx.user, "vertical")

    probe =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.mock.tenant_id,
        name: "Layout probe #{System.unique_integer([:positive])}",
        type: :probe,
        enabled: true,
        priority: 50,
        status_code: 200,
        timeout_ms: 1_000,
        conditions: %{},
        target_url: "https://layout.example.com/"
      })
      |> Ash.create!(authorize?: false, tenant: ctx.mock.tenant_id)

    view = open_workbench(log_in_user(ctx.conn, user), "test:#{probe.id}")

    assert test_layout(view) =~ ~s(data-layout="parallel")
    refute has_element?(view, "#p0-test-layout-vertical")
  end

  describe "Settings" do
    @path "/settings?settings_tab=preferences"

    defp save(view, layout) do
      view
      |> element("#settings-preferences-form")
      |> render_change(%{
        "form" => %{
          "timezone" => "UTC",
          "pause_on_focus_lost" => "true",
          "default_editor_layout" => layout
        }
      })
    end

    defp reload(user), do: Ash.get!(User, user.id, authorize?: false)

    test "saves the layout, and Not set clears it", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @path)

      save(view, "vertical")
      assert reload(ctx.user).default_editor_layout == "vertical"

      save(view, "")
      assert reload(ctx.user).default_editor_layout == nil
    end

    test "refuses a layout that does not exist", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @path)

      save(view, "diagonal")
      assert reload(ctx.user).default_editor_layout == nil
    end

    test "a new default drops the carried layouts from the address", ctx do
      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.user),
          @path <> "&pipeline_layout=parallel&test_layout=parallel&time_range=1h"
        )

      save(view, "text")

      to = assert_patch(view)
      refute to =~ "pipeline_layout"
      refute to =~ "test_layout"
      assert to =~ "time_range=1h"
    end
  end
end
