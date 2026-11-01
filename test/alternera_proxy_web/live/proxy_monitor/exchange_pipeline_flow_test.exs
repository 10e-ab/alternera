defmodule AlterneraProxyWeb.ProxyMonitor.ExchangePipelineFlowTest do
  @moduledoc """
  From an exchange, Show and the table's Pipelines badge open the flow of the
  innermost pipeline of the cascade that still exists, on Executions with this
  exchange's execution picked. With none left they keep the Pipeline Executions
  dialog; All steps beside Show keeps it reachable otherwise.

  Show knows its pipeline: the expanded exchange has read them. A row has not,
  so the badge resolves it on the click and the row costs no query
  (`PipelineExecutionsModal.open_flow/5`).
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Components.HttpExchangeComponents
  alias AlterneraProxyWeb.WorkbenchLive

  @monitor "/monitor?monitor_tab=http&time_range=60"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        current_tenant_id: tenant.id,
        timezone: "UTC",
        role: :tenant_admin,
        auto_pause_on_expand: false
      })

    [outer, middle, inner] =
      for {name, priority} <- [{"Outer", 10}, {"Middle", 20}, {"Inner", 30}] do
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "cascade.example.test",
          priority: priority
        })
      end

    exchange =
      create_http_exchange(tenant, %{
        url: "https://cascade.example.test/orders",
        applied_pipeline_ids: [outer.id, middle.id, inner.id]
      })

    [outer, middle, inner]
    |> Enum.with_index()
    |> Enum.each(fn {pipeline, order} ->
      record_execution(tenant, pipeline, exchange, %{"steps" => [], "pipeline_order" => order})
    end)

    {:ok,
     conn: log_in_user(conn, user),
     user: user,
     tenant: tenant,
     outer: outer,
     middle: middle,
     inner: inner,
     exchange: exchange}
  end

  defp record_execution(tenant, pipeline, exchange, summary) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      summary: summary,
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: tenant.id, authorize?: false)
  end

  defp destroy!(pipeline),
    do: Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)

  defp flow_key(pipeline, exchange),
    do: "pipeline-flow:#{pipeline.id}?exchange=#{exchange.id}&pipeline_tab=executions"

  defp monitor(ctx) do
    {:ok, view, _html} = live(ctx.conn, @monitor)
    render_async(view, 5_000)
    assert_row_rendered(view, ctx.exchange.id)
    view
  end

  defp expanded(ctx) do
    view = monitor(ctx)

    view
    |> element("#http-tab [data-row-id='#{ctx.exchange.id}'] .main-row-content")
    |> render_click()

    view
  end

  defp backdate(table, tenant, id, new_id) do
    Repo.query!(
      "UPDATE #{table} SET id = $1 WHERE tenant_id = $2 AND id = $3",
      [Ecto.UUID.dump!(new_id), Ecto.UUID.dump!(tenant.id), Ecto.UUID.dump!(id)]
    )
  end

  defp assert_row_rendered(view, id, tries \\ 100) do
    cond do
      render(view) =~ ~s(data-row-id="#{id}") ->
        :ok

      tries > 0 ->
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)

      true ->
        flunk("row #{id} never rendered")
    end
  end

  defp assert_flow(path, pipeline, ctx) do
    uri = URI.parse(path)
    assert uri.path == "/pipelines/#{pipeline.id}/flow"

    assert URI.decode_query(uri.query) == %{
             "exchange" => ctx.exchange.id,
             "pipeline_tab" => "executions",
             "tenant_id" => ctx.tenant.id
           }
  end

  defp attribute(view, selector, name) do
    [value] =
      view
      |> element(selector)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute(name)

    value
  end

  describe "Show on an expanded exchange" do
    test "points to the innermost pipeline's flow on Executions", ctx do
      view = expanded(ctx)
      show = "#show-pipeline-flow-#{ctx.exchange.id}"

      assert view |> element(show) |> render() =~ "Show"
      assert_flow(attribute(view, show, "href"), ctx.inner, ctx)
      assert attribute(view, show, "data-workbench-open") == flow_key(ctx.inner, ctx.exchange)
    end

    test "a deleted innermost pipeline gives way to the next one out", ctx do
      destroy!(ctx.inner)
      view = expanded(ctx)
      show = "#show-pipeline-flow-#{ctx.exchange.id}"

      assert_flow(attribute(view, show, "href"), ctx.middle, ctx)
      assert attribute(view, show, "data-workbench-open") == flow_key(ctx.middle, ctx.exchange)
    end

    test "with every pipeline deleted Show keeps the dialog and All steps is gone", ctx do
      Enum.each([ctx.outer, ctx.middle, ctx.inner], &destroy!/1)
      view = expanded(ctx)

      refute has_element?(view, "#show-pipeline-flow-#{ctx.exchange.id}")
      show = element(view, "#show-pipeline-executions-#{ctx.exchange.id}")
      assert render(show) =~ "Show"
      refute render(show) =~ "All steps"

      render_click(show)
      assert has_element?(view, "#pipeline-executions-modal-content")
    end
  end

  describe "All steps" do
    test "stands beside Show and opens the dialog", ctx do
      view = expanded(ctx)
      link = element(view, "#show-pipeline-executions-#{ctx.exchange.id}")

      assert render(link) =~ "All steps"

      assert has_element?(
               view,
               "#show-pipeline-executions-#{ctx.exchange.id}" <>
                 "[data-workbench-open='pipeline-executions:#{ctx.exchange.id}']"
             )

      render_click(link)
      assert has_element?(view, "#pipeline-executions-modal-content")
    end
  end

  describe "the Pipelines badge" do
    test "goes to the innermost pipeline's flow on the monitor", ctx do
      view = monitor(ctx)
      view |> element("#http-tab #pipelines-badge-#{ctx.exchange.id}") |> render_click()

      {path, _flash} = assert_redirect(view)
      assert_flow(path, ctx.inner, ctx)
    end

    test "goes to the innermost pipeline's flow on Search", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/search?url=cascade.example.test&time_range=1440")

      render_async(view, 5_000)
      assert_row_rendered(view, ctx.exchange.id)
      view |> element("#pipelines-badge-#{ctx.exchange.id}") |> render_click()

      {path, _flash} = assert_redirect(view)
      assert_flow(path, ctx.inner, ctx)
    end

    test "a deleted innermost pipeline gives way to the next one out", ctx do
      destroy!(ctx.inner)
      view = monitor(ctx)
      view |> element("#http-tab #pipelines-badge-#{ctx.exchange.id}") |> render_click()

      {path, _flash} = assert_redirect(view)
      assert_flow(path, ctx.middle, ctx)
    end

    test "with every pipeline deleted it keeps the dialog", ctx do
      Enum.each([ctx.outer, ctx.middle, ctx.inner], &destroy!/1)
      view = monitor(ctx)
      view |> element("#http-tab #pipelines-badge-#{ctx.exchange.id}") |> render_click()

      assert has_element?(view, "#pipeline-executions-modal-content")
    end

    test "opens a Workbench tab with the Workbench on", ctx do
      set_feature_flag(:workbench_enabled, true)
      view = monitor(ctx)
      view |> element("#http-tab #pipelines-badge-#{ctx.exchange.id}") |> render_click()

      item = flow_key(ctx.inner, ctx.exchange)
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "opens the executions' tab with the Workbench on and every pipeline deleted", ctx do
      set_feature_flag(:workbench_enabled, true)
      Enum.each([ctx.outer, ctx.middle, ctx.inner], &destroy!/1)
      view = monitor(ctx)
      view |> element("#http-tab #pipelines-badge-#{ctx.exchange.id}") |> render_click()

      item = "pipeline-executions:#{ctx.exchange.id}"
      assert_push_event(view, "workbench:open", %{item: ^item})
    end

    test "a row costs no query and names no pipeline", ctx do
      counter = :counters.new(1, [])
      handler = "row-queries-#{System.unique_integer([:positive])}"
      test_pid = self()

      :telemetry.attach_many(
        handler,
        [[:alternera_proxy, :repo, :query], [:alternera_proxy, :traffic_repo, :query]],
        fn _event, _measurements, _meta, _config ->
          if self() == test_pid, do: :counters.add(counter, 1, 1)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      html =
        render_component(&HttpExchangeComponents.pipelines_applied_badge/1,
          pipelines_applied: true,
          pipeline_mode: :compiled,
          exchange_id: ctx.exchange.id
        )

      assert :counters.get(counter, 1) == 0

      refute html =~ ctx.inner.id
      refute html =~ "data-workbench-open"

      # The counter counts: a read does move it.
      assert ExchangeExecutions.innermost_pipeline(ctx.exchange.id, ctx.user, ctx.tenant.id).id ==
               ctx.inner.id

      assert :counters.get(counter, 1) > 0
    end
  end

  describe "ExchangeExecutions.innermost_pipeline/3" do
    test "nil for an exchange that is not stored", ctx do
      assert ExchangeExecutions.innermost_pipeline(
               Uniq.UUID.uuid7(),
               ctx.user,
               ctx.tenant.id
             ) == nil
    end

    test "another tenant's viewer finds none", ctx do
      other = create_tenant()

      assert ExchangeExecutions.innermost_pipeline(ctx.exchange.id, ctx.user, other.id) == nil
    end
  end

  describe "the flow it opens" do
    setup ctx do
      # An exchange and execution of two days ago, outside the tab's Today:
      # their ids are their time.
      at = DateTime.add(DateTime.utc_now(), -2, :day)

      recent =
        create_http_exchange(ctx.tenant, %{
          url: "https://cascade.example.test/old",
          applied_pipeline_ids: [ctx.inner.id]
        })

      old = %{id: UUIDv7.from_datetime(at), url: recent.url}
      backdate("http_exchanges", ctx.tenant, recent.id, old.id)

      execution = record_execution(ctx.tenant, ctx.inner, old, %{"steps" => []})
      backdate("pipeline_executions", ctx.tenant, execution.id, UUIDv7.from_datetime(at))

      {:ok, old: old}
    end

    test "picks an execution outside its time range, pinned over the list", ctx do
      {:ok, view, _html} =
        live(
          ctx.conn,
          "/pipelines/#{ctx.inner.id}/flow?exchange=#{ctx.old.id}&pipeline_tab=executions"
        )

      assert has_element?(view, "#pipeline-flow-execution-pinned[aria-current='true']")
      assert :sys.get_state(view.pid).socket.assigns.flow.executions.picked == ctx.old.id
    end

    test "does so in a Workbench tab too", ctx do
      set_feature_flag(:workbench_enabled, true)
      {:ok, view, _html} = live_isolated(ctx.conn, WorkbenchLive, session: %{})
      render_hook(view, "init", %{"url" => "http://localhost/monitor", "stored" => nil})

      render_hook(view, "open", %{
        "item" => "pipeline-flow:#{ctx.inner.id}?exchange=#{ctx.old.id}&pipeline_tab=executions"
      })

      assert has_element?(view, "[id$='-execution-pinned'][aria-current='true']")
    end
  end
end
