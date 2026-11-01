defmodule AlterneraProxyWeb.Components.HttpExchangeAppliedPipelinesTest do
  @moduledoc """
  The expanded exchange's Applied Pipelines list: each pipeline that applied
  is named, with its Show link, however many applied; a pipeline
  deleted since keeps the name its versions last recorded, marked deleted
  and with no links. Show opens a pipeline that exists on its flow's
  Executions, previewing the exchange; a deleted one, at the revision the
  exchange recorded, from its versions.
  """
  use AlterneraProxy.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]
  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents

  setup do
    {:ok, tenant: create_tenant(%{})}
  end

  defp details(tenant, pipeline_ids, revisions \\ %{}) do
    exchange = %{
      id: Ecto.UUID.generate(),
      method: "GET",
      url: "https://shop.example/orders",
      status_code: 200,
      response_time_us: 1_000,
      response_text_body: "ok",
      tenant_id: tenant.id,
      pipelines_applied: true,
      applied_pipeline_ids: pipeline_ids,
      applied_pipeline_revisions: revisions,
      pipeline_evaluation_mode: :interpreted
    }

    html = render_component(&HttpExchangeComponents.http_exchange_details/1, exchange: exchange)
    {exchange, LazyHTML.from_fragment(html)}
  end

  defp row(doc, exchange, index),
    do: LazyHTML.query(doc, "#exchange-applied-pipeline-#{exchange.id}-#{index}")

  defp href(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.attribute("href")

  defp destroy!(pipeline),
    do: Ash.destroy!(pipeline, authorize?: false, tenant: pipeline.tenant_id)

  test "a single pipeline is named, with its Show link", %{tenant: tenant} do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Orders auth"})
    {exchange, doc} = details(tenant, [pipeline.id])

    assert row(doc, exchange, 0) |> LazyHTML.text() =~ "Orders auth"

    refute row(doc, exchange, 0) |> LazyHTML.text() =~
             "Pipeline #{String.slice(pipeline.id, 0, 8)}"

    # Show: the flow on Executions, previewing this exchange.
    [show] = href(doc, "#show-pipeline-#{pipeline.id}-#{exchange.id}")
    uri = URI.parse(show)
    assert uri.path == "/pipelines/#{pipeline.id}/flow"

    assert URI.decode_query(uri.query) == %{
             "exchange" => exchange.id,
             "pipeline_tab" => "executions",
             "tenant_id" => tenant.id
           }

    assert doc
           |> LazyHTML.query("#show-pipeline-#{pipeline.id}-#{exchange.id}")
           |> LazyHTML.attribute("data-workbench-open") ==
             ["pipeline-flow:#{pipeline.id}?exchange=#{exchange.id}&pipeline_tab=executions"]

    assert row(doc, exchange, 0) |> LazyHTML.query("a") |> Enum.count() == 1
    assert row(doc, exchange, 0) |> LazyHTML.text() =~ "Show"
  end

  test "skipped entries are sent to All steps, or to Show with no pipeline left",
       %{tenant: tenant} do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Skips"})

    note = fn ids ->
      exchange = %{
        id: Ecto.UUID.generate(),
        method: "GET",
        url: "https://shop.example/orders",
        status_code: 200,
        response_time_us: 1_000,
        response_text_body: "ok",
        tenant_id: tenant.id,
        pipelines_applied: true,
        applied_pipeline_ids: ids,
        pipeline_changes: %{state: :gone, pipeline_count: 1, skipped_entries: 2}
      }

      html = render_component(&HttpExchangeComponents.http_exchange_details/1, exchange: exchange)

      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#exchange-pipelines-skipped-#{exchange.id}")
      |> LazyHTML.text()
    end

    assert note.([pipeline.id]) =~ "All steps lists each with its reason"
    assert note.([Ecto.UUID.generate()]) =~ "Show lists each with its reason"
  end

  test "every pipeline of a chain is named with its own links, in order", %{tenant: tenant} do
    first = insert_pipeline(%{tenant_id: tenant.id, name: "Chain first", continue: true})
    second = insert_pipeline(%{tenant_id: tenant.id, name: "Chain second", priority: 2})
    {exchange, doc} = details(tenant, [first.id, second.id])

    assert row(doc, exchange, 0) |> LazyHTML.text() =~ "Chain first"
    assert row(doc, exchange, 1) |> LazyHTML.text() =~ "Chain second"

    for pipeline <- [first, second] do
      assert [_] = href(doc, "#show-pipeline-#{pipeline.id}-#{exchange.id}")
    end
  end

  test "a deleted pipeline keeps its last name, marked deleted, without links",
       %{tenant: tenant} do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Before rename"})

    pipeline =
      pipeline
      |> Ash.Changeset.for_update(:update, %{name: "After rename"}, authorize?: false)
      |> Ash.update!(tenant: tenant.id)

    destroy!(pipeline)

    {exchange, doc} = details(tenant, [pipeline.id])
    text = row(doc, exchange, 0) |> LazyHTML.text()

    assert text =~ "After rename"
    assert text =~ "deleted"
    assert text =~ pipeline.id
    assert Enum.empty?(LazyHTML.query(doc, "#show-pipeline-#{pipeline.id}-#{exchange.id}"))
  end

  test "a chain with a deleted pipeline names both", %{tenant: tenant} do
    live = insert_pipeline(%{tenant_id: tenant.id, name: "Still here", continue: true})
    gone = insert_pipeline(%{tenant_id: tenant.id, name: "Gone now", priority: 2})
    destroy!(gone)

    {exchange, doc} = details(tenant, [live.id, gone.id])

    assert row(doc, exchange, 0) |> LazyHTML.text() =~ "Still here"
    assert row(doc, exchange, 1) |> LazyHTML.text() =~ "Gone now"
    assert [_] = href(doc, "#show-pipeline-#{live.id}-#{exchange.id}")
  end

  test "with a recorded revision, a pipeline that exists still opens on Executions",
       %{tenant: tenant} do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Orders auth"})
    {exchange, doc} = details(tenant, [pipeline.id], %{pipeline.id => 3})

    assert [show] = href(doc, "#show-pipeline-#{pipeline.id}-#{exchange.id}")

    assert URI.decode_query(URI.parse(show).query) == %{
             "exchange" => exchange.id,
             "pipeline_tab" => "executions",
             "tenant_id" => tenant.id
           }
  end

  test "a deleted pipeline with its revision is still shown, from its versions",
       %{tenant: tenant} do
    pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Gone now"})
    destroy!(pipeline)

    {exchange, doc} = details(tenant, [pipeline.id], %{pipeline.id => 1})

    assert row(doc, exchange, 0) |> LazyHTML.text() =~ "deleted"
    [show] = href(doc, "#show-pipeline-#{pipeline.id}-#{exchange.id}")
    uri = URI.parse(show)
    assert uri.path == "/pipelines/#{pipeline.id}/flow"

    assert URI.decode_query(uri.query) == %{
             "exchange" => exchange.id,
             "revision" => "1",
             "tenant_id" => tenant.id
           }

    assert doc
           |> LazyHTML.query("#show-pipeline-#{pipeline.id}-#{exchange.id}")
           |> LazyHTML.attribute("data-workbench-open") ==
             ["pipeline-flow:#{pipeline.id}?exchange=#{exchange.id}&revision=1"]
  end

  test "an id no version knows falls back to the short id", %{tenant: tenant} do
    unknown = Ecto.UUID.generate()
    {exchange, doc} = details(tenant, [unknown])

    assert row(doc, exchange, 0) |> LazyHTML.text() =~
             "Pipeline #{String.slice(unknown, 0, 8)}..."
  end
end
