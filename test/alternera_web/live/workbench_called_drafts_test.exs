defmodule AlterneraWeb.WorkbenchCalledDraftsTest do
  @moduledoc """
  A caller and the pipeline it calls open side by side in the Workbench,
  each a flow tab in Parallel, preview together
  (`Workbench.PipelineFlowItem.sync_called_drafts/2`): an unsaved change in the called pipeline re-runs the caller's
  preview on the draft, after the pause (`:workbench_called_drafts`, sent
  here at once instead of waiting), with a note naming it; once the called
  pipeline's tab closes the caller previews on the saved version again,
  and a pipeline the caller does not call changes nothing.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)

    tenant = create_tenant(%{name: "WB called drafts #{System.unique_integer([:positive])}"})
    ada = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Ada"})

    on_exit(fn ->
      stop_sessions(tenant)
      Engine.clear_cache(tenant.id)
    end)

    exchange = create_http_exchange(tenant, %{url: "https://called.example.test/orders"})

    callee =
      create_pipeline(tenant, "Callee", exchange, [
        %{
          "id" => "tag",
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]}
        }
      ])

    caller =
      create_pipeline(tenant, "Caller", exchange, [
        %{"id" => "call-it", "plugin" => "call", "settings" => %{"pipeline_id" => callee.id}}
      ])

    other = create_pipeline(tenant, "Other", exchange, [])

    {:ok,
     conn: log_in_user(conn, ada),
     tenant: tenant,
     exchange: exchange,
     callee: callee,
     caller: caller,
     other: other}
  end

  defp create_pipeline(tenant, name, exchange, steps, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "called.example.test",
          priority: 50,
          conditions: [%{"type" => "method", "operator" => "equals", "value" => "GET"}],
          source_exchange_id: exchange.id,
          before: steps
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stop_sessions(tenant) do
    for {{tenant_id, _kind, _id}, pid} <-
          Registry.select(Alternera.Editing.SessionRegistry, [
            {{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}
          ]),
        tenant_id == tenant.id,
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
  end

  # The caller in the first pane, `right` split into the second (focused).
  defp side_by_side(ctx, right) do
    {:ok, view, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})

    render_hook(view, "init", %{
      "url" => "http://localhost/pipelines?pipeline_layout=parallel",
      "stored" => nil
    })

    for pipeline <- [ctx.caller, right] do
      render_hook(view, "open", %{
        "item" => "pipeline-flow:#{pipeline.id}?exchange=#{ctx.exchange.id}"
      })
    end

    view |> element("#workbench-split-right") |> render_click()
    settle(view, ctx.tenant, [ctx.caller, right])
    view
  end

  defp settle(view, tenant, pipelines) do
    for pipeline <- pipelines,
        pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)),
        do: :sys.get_state(pid)

    _ = render(view)
    :ok
  end

  # The pause is over (`@called_drafts_ms`): the callers' previews follow.
  defp pause_over(view) do
    send(view.pid, :workbench_called_drafts)
    _ = render(view)
    :ok
  end

  defp rename(view, name) do
    view
    |> form("#p1-pipeline-editor-form", %{"pipeline" => %{"name" => name}})
    |> render_change(%{"_target" => ["pipeline", "name"]})
  end

  # The close question's Close and keep the draft, in the flow tab's footer.
  defp close_keep(pipeline),
    do: "#" <> Workbench.item_dom_id("pipeline-flow:" <> pipeline.id) <> "-flow-close-keep"

  # The caller's preview (the first pane's ids carry no prefix): its Call
  # step's row names the pipeline the call ran, which is the draft's name
  # once the draft runs.
  defp caller_preview(view), do: view |> element("#p0-pipeline-preview") |> render()

  test "a draft change in the called pipeline re-runs the caller's preview on it", ctx do
    view = side_by_side(ctx, ctx.callee)
    pause_over(view)
    refute has_element?(view, "#p0-pipeline-preview-called-drafts")
    assert caller_preview(view) =~ ctx.callee.name

    rename(view, "Callee, unsaved")
    settle(view, ctx.tenant, [ctx.callee])

    # Not before the pause.
    refute has_element?(view, "#p0-pipeline-preview-called-drafts")

    pause_over(view)

    assert has_element?(
             view,
             "#p0-pipeline-preview-called-drafts",
             "Calls the unsaved draft of «Callee, unsaved»"
           )

    assert caller_preview(view) =~ "Callee, unsaved"
    # The called pipeline's own preview runs its draft as before, no note.
    refute has_element?(view, "#p1-pipeline-preview-called-drafts")

    # Its tab closes, keeping the draft: the caller runs the saved one again.
    view |> element("#workbench-pane-1-close") |> render_click()
    view |> element(close_keep(ctx.callee)) |> render_click()
    pause_over(view)

    refute has_element?(view, "#p0-pipeline-preview-called-drafts")
    refute caller_preview(view) =~ "Callee, unsaved"
    assert caller_preview(view) =~ ctx.callee.name
  end

  test "a pipeline the caller does not call changes nothing", ctx do
    view = side_by_side(ctx, ctx.other)
    pause_over(view)

    rename(view, "Other, unsaved")
    settle(view, ctx.tenant, [ctx.other])
    pause_over(view)

    refute has_element?(view, "#p0-pipeline-preview-called-drafts")
    refute caller_preview(view) =~ "Other, unsaved"

    # The caller's editor was given nothing new, so its preview did not run again.
    %{socket: %{assigns: %{tabs: tabs}}} = :sys.get_state(view.pid)
    caller_tab = Enum.find(tabs.tabs, &(&1.key == "pipeline-flow:" <> ctx.caller.id))
    assert caller_tab.state.parallel.called_drafts == %{}
  end

  describe "a wrapper open beside its endpoint" do
    # A wrapper (a Continue, an After setting a header) and an endpoint
    # inside it, both recorded on the exchange, the wrapper first.
    setup ctx do
      wrapper =
        create_pipeline(ctx.tenant, "Wrapper", ctx.exchange, [], %{
          priority: 10,
          implementation: [%{"id" => "continue", "type" => "continue"}],
          after: [
            %{
              "id" => "stamp",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"request-id" => "1"}}]
              }
            }
          ]
        })

      endpoint =
        create_pipeline(ctx.tenant, "Endpoint", ctx.exchange, [], %{
          priority: 50,
          implementation: [
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
          ]
        })

      for {pipeline, order} <- [{wrapper, 0}, {endpoint, 1}] do
        PipelineFactory.insert_pipeline_execution(%{
          tenant_id: ctx.tenant.id,
          pipeline_id: pipeline.id,
          exchange_id: ctx.exchange.id,
          summary: %{"format" => 2, "pipeline_order" => order, "steps" => []}
        })
      end

      %{wrapper: wrapper, endpoint: endpoint}
    end

    test "a draft change in the wrapper re-runs the endpoint's way out on it", ctx do
      view = side_by_side(%{ctx | caller: ctx.endpoint}, ctx.wrapper)
      pause_over(view)

      way_out = "#p0-pipeline-preview-way-out-#{ctx.wrapper.id}"
      assert has_element?(view, way_out, ctx.wrapper.name)
      refute has_element?(view, "#p0-pipeline-preview-wrapper-drafts")

      rename(view, "Wrapper, unsaved")
      settle(view, ctx.tenant, [ctx.wrapper])
      pause_over(view)

      assert has_element?(
               view,
               "#p0-pipeline-preview-wrapper-drafts",
               "Runs the unsaved draft of «Wrapper, unsaved» around this one"
             )

      refute has_element?(view, "#p0-pipeline-preview-called-drafts")
      assert has_element?(view, way_out, "Wrapper, unsaved")
      assert has_element?(view, way_out <> "-draft", "unsaved draft")

      view |> element("#workbench-pane-1-close") |> render_click()
      view |> element(close_keep(ctx.wrapper)) |> render_click()
      pause_over(view)

      refute has_element?(view, "#p0-pipeline-preview-wrapper-drafts")
      assert has_element?(view, way_out, ctx.wrapper.name)
      refute has_element?(view, way_out, "Wrapper, unsaved")
      refute has_element?(view, way_out <> "-draft")
    end
  end
end
