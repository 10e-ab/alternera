defmodule AlterneraProxyWeb.PipelinesLive.ListReplayTest do
  @moduledoc """
  Send a request from the pipelines list: the row's send icon opens a popover
  of what can be sent, read on the click, and a pick opens the Replay dialog,
  hosted on the list.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.ApiDefinitions.Import
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Components.ReplayModal

  @tree "/pipelines"
  @table "/pipelines?pipelines_view=table"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "list-replay-#{System.unique_integer([:positive])}@example.com",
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
          name: "List replay #{System.unique_integer([:positive])}",
          host_pattern: "list-replay.example.test",
          priority: 100,
          enabled: true,
          labels: %{"host" => "list-replay.example.test"},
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
      url: "https://list-replay.example.test#{path}?token=secret",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{},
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

  # The tree, with the pipeline's row in it.
  defp tree(conn, _pipeline) do
    {:ok, view, _html} = live(conn, @tree)
    render_async(view)
    render(view)
    expand_all(view)
    view
  end

  defp expand_all(view) do
    for _level <- 1..3 do
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("button[phx-click='toggle_labels_node'][aria-expanded='false']")
      |> Enum.each(fn node ->
        [path] = LazyHTML.attribute(node, "phx-value-path")
        render_click(view, "toggle_labels_node", %{"path" => path})
      end)
    end
  end

  defp open_picker(view, pipeline) do
    view |> element("#pipeline-tree-replay-#{pipeline.id}") |> render_click()
    view
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp modal(view) do
    {cid_to_component, _id_to_cid, _uuids} = :sys.get_state(view.pid).components

    Enum.find_value(cid_to_component, fn
      {_cid, {_module, "pipelines-replay-modal", assigns, _private, _prints}} -> assigns
      _other -> nil
    end)
  end

  test "the popover is read on the click, not per row", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    record(tenant, pipeline, exchange(tenant))

    view = tree(conn, pipeline)

    assert has_element?(view, "#pipeline-tree-replay-#{pipeline.id}")
    assert assigns(view).replay_picker == nil
    refute has_element?(view, "#replay-picker")

    open_picker(view, pipeline)

    assert has_element?(view, "#replay-picker")
  end

  test "it lists Connected and the five newest, path only", %{conn: conn, tenant: tenant} do
    connected = exchange(tenant, "/connected")
    pipeline = pipeline(tenant, %{source_exchange_id: connected.id})
    runs = for n <- 1..6, do: record(tenant, pipeline, exchange(tenant, "/item-#{n}"))

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert has_element?(view, "#replay-picker-connected", "Connected")
    assert has_element?(view, "#replay-picker-connected", "/connected")

    for run <- Enum.drop(runs, 1), do: assert(has_element?(view, "#replay-picker-row-#{run.id}"))
    refute has_element?(view, "#replay-picker-row-#{hd(runs).id}")

    assert has_element?(view, "#replay-picker-row-#{List.last(runs).id}", "/item-6")
    assert has_element?(view, "#replay-picker-row-#{List.last(runs).id}", "200 ok")
    refute render(view) =~ "token=secret"
    assert has_element?(view, "#replay-picker-all")

    # Two tabs, Recent first: its panel holds the rows, the other is hidden.
    assert has_element?(view, "#replay-picker-tabs[role='tablist']")

    assert has_element?(
             view,
             "#replay-picker-tab-recent.alternera-tab-active[role='tab'][aria-selected='true']" <>
               "[aria-controls='replay-picker-recent']",
             "Recent 6"
           )

    assert has_element?(
             view,
             "#replay-picker-tab-examples[role='tab'][aria-selected='false']" <>
               "[aria-controls='replay-picker-examples']",
             "Examples"
           )

    refute has_element?(view, "#replay-picker-tab-examples.alternera-tab-active")

    assert has_element?(
             view,
             "#replay-picker-recent[role='tabpanel']:not(.hidden) #replay-picker-connected"
           )

    assert has_element?(
             view,
             "#replay-picker-recent #replay-picker-row-#{List.last(runs).id}"
           )

    assert has_element?(
             view,
             "#replay-picker-examples.hidden[role='tabpanel'] #replay-picker-examples-empty",
             "This pipeline has no examples."
           )

    # The footer is under both panels, in neither.
    refute has_element?(view, "[role='tabpanel'] #replay-picker-new")
    refute has_element?(view, "[role='tabpanel'] #replay-picker-all")
    assert has_element?(view, "#replay-picker-list > div > #replay-picker-new")
  end

  test "with nothing recorded it says so", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert has_element?(
             view,
             "#replay-picker-recent #replay-picker-empty",
             "No recorded requests yet."
           )

    # No examples either: it stays on Recent.
    assert has_element?(view, "#replay-picker-tab-recent[aria-selected='true']", "Recent")
    refute has_element?(view, "#replay-picker-tab-recent", "Recent 0")
    assert has_element?(view, "#replay-picker-recent:not(.hidden)")
    assert has_element?(view, "#replay-picker-examples.hidden")
  end

  test "New request is offered, also with nothing recorded, and opens the dialog",
       %{conn: conn, tenant: tenant} do
    pipeline =
      pipeline(tenant, %{
        conditions: [%{"type" => "path", "operator" => "equals", "value" => "/orders"}]
      })

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert has_element?(view, "#replay-picker-empty")
    view |> element("#replay-picker-new") |> render_click()
    render(view)

    refute has_element?(view, "#replay-picker")
    dialog = modal(view)
    assert dialog.open
    assert dialog.exchange_id == nil
    assert dialog.url == "https://list-replay.example.test/orders"
    assert dialog.method == "GET"
  end

  test "Examples lists the examples of the operations it implements; a pick tries one",
       %{conn: conn, tenant: tenant, user: user} do
    {:ok, _result} =
      Import.run(
        tenant.id,
        user,
        """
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
                    found: {value: o-1}
              responses:
                "200": {description: An order}
        """,
        {:new, %{name: "Orders", namespace: "orders", hosts: ["list-replay.example.test"]}}
      )

    pipeline =
      pipeline(tenant, %{
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ]
      })

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert [example] = assigns(view).replay_picker.examples

    assert has_element?(
             view,
             "#replay-picker-examples[role='tabpanel'] #replay-picker-example-#{example.id}",
             "GET /orders/{id} · found"
           )

    # Nothing recorded and an example: it opens on Examples.
    assert has_element?(
             view,
             "#replay-picker-tab-examples.alternera-tab-active[aria-selected='true']",
             "Examples 1"
           )

    assert has_element?(view, "#replay-picker-tab-recent[aria-selected='false']")
    refute has_element?(view, "#replay-picker-tab-recent.alternera-tab-active")
    assert has_element?(view, "#replay-picker-examples:not(.hidden)")
    assert has_element?(view, "#replay-picker-recent.hidden #replay-picker-empty")
    refute has_element?(view, "#replay-picker-examples-empty")

    view |> element("#replay-picker-example-#{example.id}") |> render_click()
    render(view)

    dialog = modal(view)
    assert dialog.open
    assert dialog.url == "https://list-replay.example.test/orders/o-1"
    assert dialog.example.key == "found"
  end

  test "past twenty examples, a link to the definition's row in the API view",
       %{conn: conn, tenant: tenant, user: user} do
    keys = Enum.map_join(1..21, "\n", &"                e#{&1}: {value: o-#{&1}}")

    {:ok, _result} =
      Import.run(
        tenant.id,
        user,
        """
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
        #{keys}
              responses:
                "200": {description: An order}
        """,
        {:new, %{name: "Orders", namespace: "orders", hosts: ["list-replay.example.test"]}}
      )

    pipeline =
      pipeline(tenant, %{
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ]
      })

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    picker = assigns(view).replay_picker
    assert length(picker.examples) == 20
    assert picker.more_examples == 1
    definition_id = hd(picker.examples).definition_id

    for example <- picker.examples,
        do:
          assert(
            has_element?(view, "#replay-picker-examples #replay-picker-example-#{example.id}")
          )

    # The tab counts them all, the panel scrolls on its own.
    assert has_element?(view, "#replay-picker-tab-examples", "Examples 21")
    assert has_element?(view, "#replay-picker-examples.overflow-y-auto")

    assert has_element?(
             view,
             ~s(#replay-picker-examples-more[href="/pipelines?pipelines_tab=apis&api_definition=#{definition_id}"]),
             "1 more in the API view"
           )
  end

  test "with requests recorded it opens on Recent; an example in the other panel is still a pick",
       %{conn: conn, tenant: tenant, user: user} do
    {:ok, _result} =
      Import.run(
        tenant.id,
        user,
        """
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
                    found: {value: o-1}
              responses:
                "200": {description: An order}
        """,
        {:new, %{name: "Orders", namespace: "orders", hosts: ["list-replay.example.test"]}}
      )

    pipeline =
      pipeline(tenant, %{
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ]
      })

    run = record(tenant, pipeline, exchange(tenant, "/orders/o-9"))

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert [example] = assigns(view).replay_picker.examples
    assert has_element?(view, "#replay-picker-tab-recent[aria-selected='true']", "Recent 1")
    assert has_element?(view, "#replay-picker-tab-examples[aria-selected='false']", "Examples 1")
    assert has_element?(view, "#replay-picker-recent:not(.hidden) #replay-picker-row-#{run.id}")

    assert has_element?(
             view,
             "#replay-picker-examples.hidden #replay-picker-example-#{example.id}"
           )

    # The switch is the browser's (a `JS` command, no event): the tab says
    # which panel it shows and which it hides.
    [switch] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#replay-picker-tab-examples")
      |> LazyHTML.attribute("phx-click")

    assert switch =~ "#replay-picker-examples"
    assert switch =~ "#replay-picker-recent"
    refute switch =~ "push"

    view |> element("#replay-picker-example-#{example.id}") |> render_click()
    render(view)

    dialog = modal(view)
    assert dialog.open
    assert dialog.example.key == "found"
  end

  test "the Connected row reads the stored copy when the exchange is gone",
       %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    gone = exchange(tenant, "/gone")
    copy = ExchangeSnapshot.build_for_pipeline(gone)

    Repo.query!(
      "UPDATE pipelines SET source_exchange_id = $1, linked_exchange_snapshot = $2, " <>
        "linked_exchange_snapshot_at = now() WHERE id = $3",
      [Ecto.UUID.dump!(gone.id), copy, Ecto.UUID.dump!(pipeline.id)]
    )

    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
      Ecto.UUID.dump!(tenant.id),
      Ecto.UUID.dump!(gone.id)
    ])

    view = conn |> tree(pipeline) |> open_picker(pipeline)

    assert has_element?(view, "#replay-picker-connected", "GET /gone")
    assert has_element?(view, "#replay-picker-connected", "stored copy")
    refute render(view) =~ "token=secret"

    view |> element("#replay-picker-connected") |> render_click()
    render(view)

    dialog = modal(view)
    assert dialog.open
    assert dialog.exchange_id == gone.id
    assert has_element?(view, "#replay-pipeline-source", "from the stored copy of")
  end

  test "a pick opens the dialog on the list", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    shown = exchange(tenant)
    run = record(tenant, pipeline, shown)

    view = conn |> tree(pipeline) |> open_picker(pipeline)
    view |> element("#replay-picker-row-#{run.id}") |> render_click()
    render(view)

    assigns = modal(view)
    assert assigns.open
    assert assigns.exchange_id == shown.id
    assert assigns.pipeline.id == to_string(pipeline.id)
    assert assigns.pipeline.revision == pipeline.revision
    assert assigns(view).replay_picker == nil
  end

  test "a pick of an id not offered is refused", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    record(tenant, pipeline, exchange(tenant))
    elsewhere = exchange(tenant, "/elsewhere")

    view = conn |> tree(pipeline) |> open_picker(pipeline)
    render_click(view, "replay_picker_pick", %{"exchange" => elsewhere.id})

    assert assigns(view).replay == nil
    assert modal(view) == nil
  end

  test "a pick with no popover open is refused", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    shown = exchange(tenant)
    record(tenant, pipeline, shown)

    view = tree(conn, pipeline)
    render_click(view, "replay_picker_pick", %{"exchange" => shown.id})

    assert assigns(view).replay == nil
  end

  test "a private pipeline offers nothing", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant, %{private: true})

    view = tree(conn, pipeline)

    refute has_element?(view, "#pipeline-tree-replay-#{pipeline.id}")

    render_click(view, "replay_picker_open", %{"id" => pipeline.id})
    assert assigns(view).replay_picker == nil
  end

  test "a member who may not replay is offered nothing", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)

    viewer = AlterneraProxy.MaskingFixtures.member(tenant, "log_viewer")

    view = conn |> log_in_user(viewer) |> tree(pipeline)

    refute has_element?(view, "#pipeline-tree-replay-#{pipeline.id}")

    render_click(view, "replay_picker_open", %{"id" => pipeline.id})
    assert assigns(view).replay_picker == nil
  end

  test "the table's menu offers it, in a dialog", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    run = record(tenant, pipeline, exchange(tenant))

    {:ok, view, _html} = live(conn, @table)
    render_async(view)
    render(view)

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    view |> element("#pipeline-details-replay-#{pipeline.id}") |> render_click()

    assert has_element?(view, "#replay-picker-dialog #replay-picker-row-#{run.id}")
  end

  test "Show on the flow goes to the flow's Executions on the exchange",
       %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)
    view = tree(conn, pipeline)
    id = Ecto.UUID.generate()

    send(
      view.pid,
      {ReplayModal, :show_run, "pipelines-replay-modal",
       %{pipeline_id: to_string(pipeline.id), exchange_id: id}}
    )

    assert_redirect(view, "/pipelines/#{pipeline.id}/flow?exchange=#{id}&pipeline_tab=executions")
  end
end
