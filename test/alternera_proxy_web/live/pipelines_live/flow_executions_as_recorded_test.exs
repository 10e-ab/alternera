defmodule AlterneraProxyWeb.PipelinesLive.FlowExecutionsAsRecordedTest do
  @moduledoc """
  The flow's Executions tab shows the execution picked As recorded
  (`FlowExecutionMode`): the revision it ran on, read only, with the
  recorded outcomes and nothing run again; the Preview toggle runs the
  exchange through a revision picked (the draft, the current one, an
  earlier one), kept in the address as `?execution_preview=`. An open
  draft is never drawn nor changed by As recorded.

  The pipeline holds a response cache: its execution was recorded as a
  miss whose Close kept the response, which a preview (a dry run, that
  never stores) says it would not keep.

  async: false — the response cache stores and an editing session are shared.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.PipelinesLive.FlowState

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-as-recorded-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "As recorded #{System.unique_integer([:positive])}",
          host_pattern: "as-recorded-#{tenant.id}.example.test",
          priority: 50,
          enabled: true,
          before: [
            %{"id" => "rc", "plugin" => "response_cache", "settings" => %{"key" => "fixed"}}
          ],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}],
          after: [%{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://as-recorded-#{tenant.id}.example.test/rates",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{},
      response_headers: %{"content-type" => "text/plain"},
      response_text_body: "fresh",
      response_body_size: 5,
      response_storage_type: :inline_text,
      response_content_type: "text/plain",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # As traffic recorded it: the lookup missed, the Close kept the response.
  @kept_steps [
    %{
      "id" => "rc",
      "plugin" => "response_cache",
      "path" => "before/0",
      "outcome" => "applied",
      "time_us" => 41,
      "summary" => %{"cache" => %{"status" => "miss", "key" => "fixed"}}
    },
    %{
      "id" => "rc-close",
      "plugin" => "close",
      "path" => "after/0",
      "outcome" => "applied",
      "time_us" => 17,
      "summary" => %{"cache" => %{"status" => "miss", "kept" => true}}
    }
  ]

  defp record(tenant, pipeline, exchange, attrs \\ %{}) do
    PipelineExecution
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          pipeline_id: pipeline.id,
          pipeline_revision: pipeline.revision,
          exchange_id: exchange.id,
          method: "GET",
          original_url: exchange.url,
          transformed_url: exchange.url,
          conditions_matched: true,
          summary: %{"steps" => @kept_steps},
          execution_time_us: 900,
          step_time_us: 58,
          success: true
        },
        attrs
      )
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp executions(conn, pipeline, query \\ "") do
    {:ok, view, _html} =
      live(conn, ~p"/pipelines/#{pipeline}/flow" <> "?pipeline_tab=executions" <> query)

    render_async(view)
    view
  end

  defp flow(view), do: :sys.get_state(view.pid).socket.assigns.flow

  # The pills a node's box shows, as their text.
  defp pills(view, path) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s|[data-flow-node="#{path}"] .alternera-pill|)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp mode(view, mode) do
    view |> element("#pipeline-flow-execution-mode-#{mode}") |> render_click()
    render_async(view)
    view
  end

  defp preview_against(view, value) do
    view
    |> element("#pipeline-flow-execution-preview-form")
    |> render_change(%{"revision" => value})

    render_async(view)
    view
  end

  defp heading(view),
    do:
      view
      |> element("#pipeline-flow-execution-mode-heading")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

  defp query_of(view), do: view |> assert_patch() |> URI.parse() |> Map.get(:query) |> to_string()

  defp save_revision(tenant, pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, tenant: tenant.id, authorize?: false)
    |> Ash.update!(tenant: tenant.id, authorize?: false)
  end

  test "opening Executions shows the recorded revision and path, running nothing",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
    assert heading(view) =~ "As recorded · rev #{pipeline.revision} ·"

    # The Close kept the response, as recorded; a dry run never stores.
    assert "kept" in pills(view, "after/0")
    refute "not kept" in pills(view, "after/0")
    assert "miss" in pills(view, "before/0")

    # The current revision with no draft: the flow as opened, run again for nothing.
    state = flow(view)
    assert FlowState.recorded_view?(state)
    refute FlowState.view_only?(state)
    assert state.executions.home == nil
    assert state.preview.dry == nil

    assert FlowState.dry_match(state) == %{
             matched?: true,
             us: nil,
             recorded?: true,
             host?: nil,
             conditions: []
           }

    # What only a preview has.
    refute has_element?(view, "#pipeline-flow-inputs-button")
    refute has_element?(view, "#pipeline-flow-ignore-cache")
    refute has_element?(view, "#pipeline-flow-execution-preview-form")

    # The Response end says the exchange's recorded status.
    render_hook(view, "select_node", %{"path" => "match"})
    assert has_element?(view, "#pipeline-flow-match-recorded")
  end

  test "Preview runs the current revision, and As recorded comes back",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    view = executions(conn, pipeline)

    mode(view, "preview")

    assert has_element?(view, "#pipeline-flow-execution-mode-preview[aria-checked='true']")
    assert heading(view) =~ "Preview · rev #{pipeline.revision} · on the exchange of"
    assert "not kept" in pills(view, "after/0")
    assert has_element?(view, "#pipeline-flow-inputs-button")
    assert has_element?(view, "#pipeline-flow-ignore-cache")
    assert match?({:ok, _}, flow(view).preview.dry)
    refute FlowState.view_only?(flow(view))

    mode(view, "recorded")

    assert heading(view) =~ "As recorded · rev #{pipeline.revision}"
    assert "kept" in pills(view, "after/0")
    refute "not kept" in pills(view, "after/0")
  end

  test "an execution of an earlier revision draws that one, and previews any",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    saved = save_revision(tenant, pipeline, %{priority: 70})
    assert saved.revision == pipeline.revision + 1

    view = executions(conn, pipeline)

    assert flow(view).revision.number == pipeline.revision
    assert FlowState.historical?(flow(view))
    assert heading(view) =~ "As recorded · rev #{pipeline.revision}"
    assert "kept" in pills(view, "after/0")
    # Not the flow page's own revision callout: the bar says what is drawn.
    refute has_element?(view, "#pipeline-flow-revision")

    mode(view, "preview")
    assert heading(view) =~ "Preview · rev #{saved.revision}"
    assert flow(view).pipeline.revision == saved.revision
    assert query_of(view) =~ "execution_preview=current"

    assert has_element?(
             view,
             "#pipeline-flow-execution-preview-revision option[value='#{pipeline.revision}']",
             "(recorded)"
           )

    preview_against(view, to_string(pipeline.revision))

    assert heading(view) =~ "Preview · rev #{pipeline.revision}"
    assert flow(view).revision.number == pipeline.revision
    assert match?({:ok, _}, flow(view).preview.dry)
    assert "not kept" in pills(view, "after/0")
    assert query_of(view) =~ "execution_preview=#{pipeline.revision}"

    # Another tab draws the flow as it was opened again.
    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert flow(view).pipeline.revision == saved.revision
    refute FlowState.historical?(flow(view))
    refute FlowState.view_only?(flow(view))
  end

  test "an open draft is neither drawn nor changed, and can be previewed",
       %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
    record(tenant, pipeline, exchange(tenant))

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", "name"], "pipeline" => %{"name" => "In draft"}})

    before = key |> Sessions.lookup() |> Session.snapshot()
    assert before.document["name"] == "In draft"

    view |> element("#pipeline-flow-mode-executions") |> render_click()
    render_async(view)

    # As recorded: the saved revision, no draft.
    assert flow(view).draft == nil
    assert flow(view).drawn_from.name == pipeline.name
    assert "kept" in pills(view, "after/0")

    # Preview offers the draft first.
    mode(view, "preview")
    assert heading(view) =~ "Preview · your draft"
    assert flow(view).draft.dirty?
    assert has_element?(view, "#pipeline-flow-execution-preview-revision option[value='draft']")

    preview_against(view, "current")
    assert flow(view).draft == nil
    assert heading(view) =~ "Preview · rev #{pipeline.revision}"

    mode(view, "recorded")

    view |> element("#pipeline-flow-mode [phx-value-tab='configuration']") |> render_click()
    assert flow(view).draft.dirty?

    after_ = key |> Sessions.lookup() |> Session.snapshot()
    assert after_.document == before.document
    assert after_.changes == before.changes

    stored =
      Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

    assert stored.name == pipeline.name
    assert stored.revision == pipeline.revision
  end

  test "the preview choice is in the address: a reload shows it; another pick is As recorded",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    older = record(tenant, pipeline, exchange(tenant))
    record(tenant, pipeline, exchange(tenant))

    view = executions(conn, pipeline)
    mode(view, "preview")
    assert query_of(view) =~ "execution_preview=current"

    reloaded = executions(conn, pipeline, "&execution_preview=current")
    assert has_element?(reloaded, "#pipeline-flow-execution-mode-preview[aria-checked='true']")
    assert heading(reloaded) =~ "Preview · rev #{pipeline.revision}"

    reloaded |> element("#pipeline-flow-execution-pick-#{older.id}") |> render_click()
    render_async(reloaded)

    assert has_element?(reloaded, "#pipeline-flow-execution-mode-recorded[aria-checked='true']")
    refute query_of(reloaded) =~ "execution_preview"
  end

  test "a step that failed in a body phase says why in its box",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    failed_close = %{
      "id" => "rc-close",
      "plugin" => "close",
      "path" => "after/0",
      "outcome" => "skipped",
      "response_body" => %{"outcome" => "failed", "error" => "json.decode: unexpected byte"}
    }

    record(tenant, pipeline, exchange(tenant), %{
      success: false,
      summary: %{"steps" => [hd(@kept_steps), failed_close]}
    })

    view = executions(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "after/0"})

    assert %{"after/0" => [%{label: "Failed", lines: [{:del, "json.decode: unexpected byte"}]}]} =
             FlowState.canvas_changes(flow(view))
  end

  test "entering the tab again keeps the drawing of the same revision",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    record(tenant, pipeline, exchange(tenant))
    save_revision(tenant, pipeline, %{priority: 70})

    view = executions(conn, pipeline)
    drawn = flow(view)
    assert drawn.revision.number == pipeline.revision

    render_click(view, "details_tab", %{"tab" => "executions"})

    again = flow(view)
    assert again.revision.number == pipeline.revision
    assert again.executions.home == drawn.executions.home
    assert again.drawn_from == drawn.drawn_from
    assert "kept" in pills(view, "after/0")
  end

  test "an execution with no revision lays its outcomes over the pipeline as it is",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    steps =
      @kept_steps ++
        [%{"id" => "gone", "plugin" => "rewrite", "path" => "before/4", "outcome" => "applied"}]

    record(tenant, pipeline, exchange(tenant), %{
      pipeline_revision: nil,
      summary: %{"steps" => steps}
    })

    view = executions(conn, pipeline)

    assert has_element?(view, "#pipeline-flow-recorded-gap", "recorded before revisions")
    assert has_element?(view, "#pipeline-flow-recorded-gap-unplaced", "gone")
    assert "kept" in pills(view, "after/0")
    assert FlowState.view_only?(flow(view))
  end
end
