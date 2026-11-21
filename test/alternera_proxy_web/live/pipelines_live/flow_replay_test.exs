defmodule AlterneraProxyWeb.PipelinesLive.FlowReplayTest do
  @moduledoc """
  Sending a request from the flow: the Execution panel's button, the selected
  row's icon and the heading's Send request open the Replay dialog on an
  exchange the flow offers, for a member who may replay, on a pipeline
  requests reach; with no execution picked the heading's opens the chooser
  of the pipelines list (`ReplayPicker`), examples included. The replay's mark on the row and the panel (`replay_of`).
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ApiExamples
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Pipelines.ReplayRun
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Components.ReplayModal
  alias AlterneraProxyWeb.PipelinesLive.FlowExecutions
  alias AlterneraProxyWeb.PipelinesLive.ReplayPicker
  alias AlterneraProxyWeb.Workbench
  alias AlterneraProxyWeb.Workbench.ReplayItem
  alias AlterneraProxyWeb.WorkbenchLive

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-replay-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Flow replay #{System.unique_integer([:positive])}",
          host_pattern: "flow-replay.example.test",
          priority: 100,
          enabled: true,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp exchange(tenant, path \\ "/items") do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://flow-replay.example.test#{path}",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{"x-trace" => "abc"},
      response_headers: %{},
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp record(tenant, pipeline, exchange) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      pipeline_revision: pipeline.revision,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: %{"steps" => []},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp executions(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_tab=executions")
    view
  end

  defp flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  defp replay(view), do: :sys.get_state(view.pid).socket.assigns.replay

  defp modal(view, id) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, ^id, assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  defp delete_exchange(tenant, exchange) do
    args = [Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(exchange.id)]
    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", args)
  end

  describe "the offers" do
    test "the panel's button and the selected row's icon open the dialog on its exchange",
         %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      older = record(tenant, pipeline, exchange(tenant, "/older"))
      shown = exchange(tenant, "/newest")
      newest = record(tenant, pipeline, shown)

      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-replay")
      assert has_element?(view, "#pipeline-flow-execution-replay-#{newest.id}")
      refute has_element?(view, "#pipeline-flow-execution-replay-#{older.id}")
      refute has_element?(view, "#pipeline-flow-execution-pick-#{newest.id} button")

      view |> element("#pipeline-flow-execution-replay") |> render_click()
      render(view)

      assert replay(view).exchange_id == shown.id
      assigns = modal(view, "pipeline-flow-replay-modal")
      assert assigns.open
      assert assigns.exchange_id == shown.id
      assert assigns.pipeline.id == to_string(pipeline.id)
      assert assigns.pipeline.name == pipeline.name
      assert assigns.pipeline.revision == pipeline.revision
      assert has_element?(view, "#replay-pipeline-pill", pipeline.name)
    end

    test "closing the dialog takes it away", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant))
      view = executions(conn, pipeline)

      view |> element("#pipeline-flow-execution-replay") |> render_click()
      assert has_element?(view, "#pipeline-flow-replay-modal")

      send(view.pid, {ReplayModal, :closed, "pipeline-flow-replay-modal"})

      # The page, not `modal/2`: a component left out of the render stays in the
      # channel's state until the client answers the diff with `cids_destroyed`,
      # which the test client sends after `render/1` has returned.
      refute has_element?(view, "#pipeline-flow-replay-modal")
      assert replay(view) == nil
    end

    test "an exchange no longer stored offers no replay", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      gone = exchange(tenant)
      execution = record(tenant, pipeline, gone)
      delete_exchange(tenant, gone)

      view = executions(conn, pipeline)

      refute has_element?(view, "#pipeline-flow-execution-replay")
      refute has_element?(view, "#pipeline-flow-execution-replay-#{execution.id}")

      render_click(view, "flow_execution_replay", %{"exchange" => gone.id})
      assert replay(view) == nil
    end

    test "an id the flow does not offer is refused", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant))
      elsewhere = exchange(tenant, "/not-this-pipelines")
      view = executions(conn, pipeline)

      render_click(view, "flow_execution_replay", %{"exchange" => elsewhere.id})

      assert replay(view) == nil
      assert modal(view, "pipeline-flow-replay-modal") == nil
    end

    test "a member who may not replay is offered nothing, and refused the event",
         %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      shown = exchange(tenant)
      record(tenant, pipeline, shown)

      viewer = AlterneraProxy.MaskingFixtures.member(tenant, "log_viewer")

      view = executions(log_in_user(conn, viewer), pipeline)

      refute has_element?(view, "#pipeline-flow-execution-replay")
      refute has_element?(view, "#pipeline-flow-send-request")

      render_click(view, "flow_execution_replay", %{"exchange" => shown.id})
      assert replay(view) == nil
    end

    test "a private pipeline offers nothing", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant, %{private: true})
      shown = exchange(tenant)
      record(tenant, pipeline, shown)

      view = executions(conn, pipeline)

      refute has_element?(view, "#pipeline-flow-execution-replay")
      refute has_element?(view, "#pipeline-flow-send-request")

      render_click(view, "flow_execution_replay", %{"exchange" => shown.id})
      assert replay(view) == nil
    end
  end

  describe "Send request in the heading" do
    test "sends the picked execution, with no chooser", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      shown = exchange(tenant)
      record(tenant, pipeline, shown)
      view = executions(conn, pipeline)

      view |> element("#pipeline-flow-send-request") |> render_click()

      assert replay(view).exchange_id == shown.id
      assert FlowExecutions.replay_picker(flow(view)) == nil
      refute has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "a pick made on Executions does not hide the chooser on another tab",
         %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      shown = exchange(tenant)
      record(tenant, pipeline, shown)
      view = executions(conn, pipeline)
      assert flow(view).executions.picked == shown.id

      render_patch(view, ~p"/pipelines/#{pipeline}/flow")
      assert flow(view).details_tab == :configuration

      view |> element("#pipeline-flow-send-request") |> render_click()

      assert replay(view) == nil
      assert has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "with none picked it opens the chooser: Connected, the newest, New request",
         %{conn: conn, tenant: tenant} do
      connected = exchange(tenant, "/connected")
      pipeline = pipeline(tenant, %{source_exchange_id: connected.id})
      last = exchange(tenant, "/last-match")
      run = record(tenant, pipeline, last)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      refute has_element?(view, "#pipeline-flow-replay-picker")

      view |> element("#pipeline-flow-send-request") |> render_click()

      assert replay(view) == nil
      assert has_element?(view, "#pipeline-flow-replay-picker-connected", "/connected")
      assert has_element?(view, "#pipeline-flow-replay-picker-row-#{run.id}", "/last-match")
      assert has_element?(view, "#pipeline-flow-replay-picker-new")
      assert has_element?(view, "#pipeline-flow-replay-picker-all")

      # Its tabs carry the flow's prefix, so a chooser of the list under a
      # Workbench tab is not switched with it.
      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-tab-recent.alternera-tab-active" <>
                 "[aria-selected='true'][aria-controls='pipeline-flow-replay-picker-recent']",
               "Recent 2"
             )

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-tab-examples[aria-selected='false']" <>
                 "[aria-controls='pipeline-flow-replay-picker-examples']"
             )

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-recent:not(.hidden) " <>
                 "#pipeline-flow-replay-picker-row-#{run.id}"
             )

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-examples.hidden " <>
                 "#pipeline-flow-replay-picker-examples-empty"
             )

      [switch] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#pipeline-flow-replay-picker-tab-examples")
        |> LazyHTML.attribute("phx-click")

      assert switch =~ "#pipeline-flow-replay-picker-examples"
      assert switch =~ "#pipeline-flow-replay-picker-tab-recent"
      refute switch =~ ~s("#replay-picker)

      view |> element("#pipeline-flow-replay-picker-row-#{run.id}") |> render_click()
      render(view)

      assert replay(view).exchange_id == last.id
      assert replay(view).pipeline.id == to_string(pipeline.id)
      refute has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "the chooser's Connected row sends the connected exchange",
         %{conn: conn, tenant: tenant} do
      connected = exchange(tenant, "/connected")
      pipeline = pipeline(tenant, %{source_exchange_id: connected.id})

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-send-request") |> render_click()
      view |> element("#pipeline-flow-replay-picker-connected") |> render_click()

      assert replay(view).exchange_id == connected.id
    end

    test "a click away closes the chooser", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      view |> element("#pipeline-flow-send-request") |> render_click()
      assert has_element?(view, "#pipeline-flow-replay-picker")

      render_click(view, "replay_picker_close", %{})

      refute has_element?(view, "#pipeline-flow-replay-picker")
      assert replay(view) == nil
    end

    for layout <- ["parallel", "text"] do
      test "in #{layout}, which has no preview bar", %{conn: conn, tenant: tenant} do
        pipeline = pipeline(tenant)
        last = exchange(tenant, "/last-match")
        run = record(tenant, pipeline, last)

        {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
        view |> element("#pipeline-flow-layout-#{unquote(layout)}") |> render_click()

        refute has_element?(view, "#pipeline-flow-preview-bar")
        view |> element("#pipeline-flow-send-request") |> render_click()

        assert has_element?(view, "#pipeline-flow-send-request-picker-new")

        view |> element("#pipeline-flow-send-request-picker-row-#{run.id}") |> render_click()

        assert replay(view).exchange_id == last.id
        refute has_element?(view, "#pipeline-flow-send-request-picker")
      end
    end

    test "with nothing recorded the chooser says so, and New request opens one on the pipeline",
         %{conn: conn, tenant: tenant} do
      pipeline =
        pipeline(tenant, %{
          host_pattern: "new-request.example.test",
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "POST"},
            %{"type" => "path", "operator" => "template", "value" => "/orders/{id}"}
          ]
        })

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      view |> element("#pipeline-flow-send-request") |> render_click()
      assert has_element?(view, "#pipeline-flow-replay-picker-empty")

      view |> element("#pipeline-flow-replay-picker-new") |> render_click()
      render(view)

      assert %{
               request: %{
                 method: "POST",
                 url: "https://new-request.example.test/orders/{id}",
                 direction: :forward
               }
             } = replay(view)

      dialog = modal(view, "pipeline-flow-replay-modal")
      assert dialog.open
      assert dialog.exchange_id == nil
      assert dialog.url == "https://new-request.example.test/orders/{id}"
      assert flow(view).edit_notice == nil
    end

    test "a draft open is passed on", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant))
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      :sys.replace_state(view.pid, fn state ->
        flow = %{state.socket.assigns.flow | unseen_draft?: true}
        put_in(state.socket.assigns.flow, flow)
      end)

      view |> element("#pipeline-flow-send-request") |> render_click()
      view |> element("#pipeline-flow-replay-picker-new") |> render_click()

      assert replay(view).draft? == true
    end

    test "a pick the chooser does not hold, or with none open, is ignored",
         %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant))
      elsewhere = exchange(tenant, "/not-this-pipelines")

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      render_click(view, "replay_picker_new", %{})
      assert replay(view) == nil

      view |> element("#pipeline-flow-send-request") |> render_click()
      render_click(view, "replay_picker_pick", %{"exchange" => elsewhere.id})
      render_click(view, "replay_picker_example", %{"example" => Ecto.UUID.generate()})

      assert replay(view) == nil
      assert has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "a member who may not replay gets no chooser", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant))
      viewer = MaskingFixtures.member(tenant, "log_viewer")

      {:ok, view, _html} = live(log_in_user(conn, viewer), ~p"/pipelines/#{pipeline}/flow")

      refute has_element?(view, "#pipeline-flow-send-request")

      render_click(view, "flow_execution_replay", %{})
      assert FlowExecutions.replay_picker(flow(view)) == nil
      refute has_element?(view, "#pipeline-flow-replay-picker")

      render_click(view, "replay_picker_new", %{})
      assert replay(view) == nil
    end
  end

  describe "the chooser's Examples" do
    @orders """
    openapi: 3.1.0
    info: {title: Orders, version: "1"}
    paths:
      /orders/{id}:
        get:
          parameters:
            - name: id
              in: path
              required: true
              schema: {type: string}
              examples:
                alpha: {value: o-1}
                beta: {value: o-2}
          responses:
            "200": {description: An order}
    """

    defp orders(tenant, user) do
      {:ok, _result} =
        Import.run(
          tenant.id,
          user,
          @orders,
          {:new, %{name: "Orders", namespace: "orders", hosts: ["flow-replay.example.test"]}}
        )

      pipeline(tenant, %{
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ]
      })
    end

    test "lists the pipeline's examples; a pick tries one through the pipeline",
         %{conn: conn, tenant: tenant, user: user} do
      pipeline = orders(tenant, user)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-send-request") |> render_click()

      assert [alpha, beta] = FlowExecutions.replay_picker(flow(view)).examples
      assert {alpha.key, beta.key} == {"alpha", "beta"}

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-example-#{alpha.id}",
               "GET /orders/{id} · alpha"
             )

      # Nothing recorded, two examples: the chooser opens on Examples.
      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-tab-examples.alternera-tab-active" <>
                 "[aria-selected='true']",
               "Examples 2"
             )

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-examples:not(.hidden) " <>
                 "#pipeline-flow-replay-picker-example-#{beta.id}"
             )

      assert has_element?(
               view,
               "#pipeline-flow-replay-picker-recent.hidden #pipeline-flow-replay-picker-empty"
             )

      view |> element("#pipeline-flow-replay-picker-example-#{beta.id}") |> render_click()
      render(view)

      dialog = modal(view, "pipeline-flow-replay-modal")
      assert dialog.open
      assert dialog.url == "https://flow-replay.example.test/orders/o-2"
      assert dialog.example.key == "beta"
      assert dialog.pipeline.id == to_string(pipeline.id)
      refute has_element?(view, "#pipeline-flow-replay-picker")
    end

    test "follow the order set by hand, not the keys'",
         %{tenant: tenant, user: user} do
      pipeline = orders(tenant, user)
      id = to_string(pipeline.id)

      {:ok, %{examples: [alpha, beta]}} = ReplayPicker.read(id, user, tenant.id)
      assert {alpha.key, beta.key} == {"alpha", "beta"}

      {:ok, :moved} =
        ApiExamples.reorder(tenant.id, alpha.definition_id, alpha.operation, [beta.id, alpha.id],
          actor: user
        )

      {:ok, %{examples: examples}} = ReplayPicker.read(id, user, tenant.id)
      assert Enum.map(examples, & &1.key) == ["beta", "alpha"]
    end

    test "in a Workbench tab, a pick opens the example's Replay tab through the pipeline",
         %{conn: conn, tenant: tenant, user: user} do
      set_feature_flag(:workbench_enabled, true)
      pipeline = orders(tenant, user)

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})
      render_hook(view, "open", %{"item" => "pipeline-flow:#{pipeline.id}"})
      render(view)

      view |> element("[id$='-send-request']") |> render_click()

      {:ok, %{examples: [alpha, _beta]}} =
        ReplayPicker.read(to_string(pipeline.id), user, tenant.id)

      view |> element("[id$='-replay-picker-example-#{alpha.id}']") |> render_click()
      render(view)

      key =
        ReplayItem.key_for(%{
          example: %{example_id: alpha.id},
          pipeline: %{id: to_string(pipeline.id)}
        })

      dialog = modal(view, Workbench.item_dom_id(key) <> "-replay")
      assert dialog.open
      assert dialog.url == "https://flow-replay.example.test/orders/o-1"
      assert dialog.example.key == "alpha"
      assert dialog.pipeline.id == to_string(pipeline.id)
      refute has_element?(view, "[id$='-replay-picker']")
    end
  end

  describe "the stored copy" do
    # The connected exchange is gone; the pipeline keeps its copy.
    defp connected_and_gone(tenant, pipeline) do
      exchange = exchange(tenant)
      copy = ExchangeSnapshot.build_for_pipeline(exchange)

      Repo.query!(
        "UPDATE pipelines SET source_exchange_id = $1, linked_exchange_snapshot = $2, " <>
          "linked_exchange_snapshot_at = now() WHERE id = $3",
        [Ecto.UUID.dump!(exchange.id), copy, Ecto.UUID.dump!(pipeline.id)]
      )

      delete_exchange(tenant, exchange)
      exchange
    end

    test "the panel's button opens the dialog from it", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      gone = connected_and_gone(tenant, pipeline)

      view = executions(conn, pipeline)

      view |> element("#pipeline-flow-execution-replay") |> render_click()
      render(view)

      assert %{copy: %{pipeline_id: id, exchange_id: exchange_id, direction: :forward}} =
               replay(view)

      assert id == to_string(pipeline.id)
      assert exchange_id == gone.id

      dialog = modal(view, "pipeline-flow-replay-modal")
      assert dialog.open
      assert dialog.exchange_id == gone.id
      assert dialog.url == gone.url
      assert has_element?(view, "#replay-pipeline-source", "from the stored copy of")
    end

    test "the heading's chooser offers it as Connected", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      gone = connected_and_gone(tenant, pipeline)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      view |> element("#pipeline-flow-send-request") |> render_click()
      assert has_element?(view, "#pipeline-flow-replay-picker-connected", "stored copy")
      view |> element("#pipeline-flow-replay-picker-connected") |> render_click()

      assert %{copy: %{exchange_id: exchange_id}} = replay(view)
      assert exchange_id == gone.id
    end

    test "a member who may not replay is refused the event", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      gone = connected_and_gone(tenant, pipeline)
      viewer = MaskingFixtures.member(tenant, "log_viewer")

      view = conn |> log_in_user(viewer) |> executions(pipeline)

      refute has_element?(view, "#pipeline-flow-execution-replay")
      render_click(view, "flow_execution_replay", %{"exchange" => gone.id})
      assert replay(view) == nil
    end
  end

  describe "Show on the flow" do
    test "the flow's Executions pick the replay's exchange", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      record(tenant, pipeline, exchange(tenant, "/source"))
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

      replayed = exchange(tenant, "/replayed")
      execution = record(tenant, pipeline, replayed)

      send(
        view.pid,
        {ReplayModal, :show_run, "pipeline-flow-replay-modal",
         %{pipeline_id: to_string(pipeline.id), exchange_id: replayed.id}}
      )

      render(view)

      assert flow(view).details_tab == :executions
      assert flow(view).executions.picked == replayed.id
      assert has_element?(view, "#pipeline-flow-execution-#{execution.id}[aria-current='true']")
    end
  end

  describe "Show on the flow, on a pipeline connected to another exchange" do
    test "previews the replay, not the connected exchange", %{conn: conn, tenant: tenant} do
      connected = exchange(tenant)
      pipeline = pipeline(tenant)
      record(tenant, pipeline, connected)

      {:ok, pipeline} =
        Ash.update(pipeline, %{source_exchange_id: connected.id},
          action: :connect_exchange,
          authorize?: false,
          tenant: tenant.id
        )

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_tab=executions")

      replayed = exchange(tenant)
      execution = record(tenant, pipeline, replayed)

      send(
        view.pid,
        {ReplayModal, :show_run, "pipeline-flow-replay-modal",
         %{pipeline_id: to_string(pipeline.id), exchange_id: replayed.id}}
      )

      render(view)

      assert flow(view).executions.picked == replayed.id
      assert flow(view).preview.exchange_id == replayed.id
      assert has_element?(view, "#pipeline-flow-execution-#{execution.id}[aria-current='true']")
    end
  end

  describe "in a Workbench tab" do
    test "the chooser's New request opens as a Replay tab", %{conn: conn, tenant: tenant} do
      set_feature_flag(:workbench_enabled, true)
      pipeline = pipeline(tenant, %{host_pattern: "workbench-new.example.test"})

      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})

      render_hook(view, "open", %{
        "item" => "pipeline-flow:#{pipeline.id}?pipeline_tab=executions"
      })

      render(view)

      view |> element("[id$='-send-request']") |> render_click()
      assert has_element?(view, "[id$='-replay-picker-empty']")
      view |> element("[id$='-replay-picker-new']") |> render_click()
      render(view)

      key = "replay:new?pipeline=#{pipeline.id}"

      assert modal(view, Workbench.item_dom_id(key) <> "-replay").url ==
               "https://workbench-new.example.test/"
    end

    test "the event opens a Replay tab, with the pipeline",
         %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      shown = exchange(tenant)
      record(tenant, pipeline, shown)

      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})

      render_hook(view, "open", %{
        "item" => "pipeline-flow:#{pipeline.id}?pipeline_tab=executions"
      })

      render(view)

      view
      |> element("[id$='-flow-execution-replay']")
      |> render_click()

      render(view)
      key = "replay:#{shown.id}?pipeline=#{pipeline.id}"
      assigns = modal(view, Workbench.item_dom_id(key) <> "-replay")
      assert assigns.open
      assert assigns.exchange_id == shown.id
      assert assigns.pipeline.id == to_string(pipeline.id)
    end
  end

  describe "the replay mark" do
    test "the row and the panel say it, and link to the source", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      source = exchange(tenant, "/source")
      source_run = record(tenant, pipeline, source)
      replayed = exchange(tenant, "/replayed")
      run = record(tenant, pipeline, replayed)
      :ok = ReplayRun.mark(replayed.id, source.id, tenant.id)

      view = executions(conn, pipeline)

      assert has_element?(
               view,
               "#pipeline-flow-execution-#{run.id} .alternera-pill-purple",
               "replay"
             )

      refute has_element?(
               view,
               "#pipeline-flow-execution-#{source_run.id} .alternera-pill-purple"
             )

      assert has_element?(view, "#pipeline-flow-execution-replay-of button", "Replay of")

      view |> element("#pipeline-flow-execution-replay-of button") |> render_click()

      assert flow(view).executions.picked == source.id
    end

    test "a source the list does not offer is plain text", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      replayed = exchange(tenant, "/replayed")
      record(tenant, pipeline, replayed)
      source = exchange(tenant, "/source-elsewhere")
      :ok = ReplayRun.mark(replayed.id, source.id, tenant.id)

      view = executions(conn, pipeline)

      assert has_element?(view, "#pipeline-flow-execution-replay-of", "Replay of")
      refute has_element?(view, "#pipeline-flow-execution-replay-of button")
    end
  end
end
