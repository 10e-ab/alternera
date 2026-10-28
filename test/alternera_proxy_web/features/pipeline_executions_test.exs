defmodule AlterneraProxyWeb.Features.PipelineExecutionsTest do
  @moduledoc """
  The Executions tab of the Pipelines page, driven through its filter
  panel and pager the way a user does it, with the rows and URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test.

  Live rows are pushed at a mounted view: the tab re-reads a live execution
  from the database to load its pipeline, so a live row only renders while its
  record exists (see `ExecutionsTabFilterOracleTest`).
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.StreamTypes

  @page "/pipelines?pipelines_tab=executions"
  @form "#pipeline-executions-filter-form"
  @table "#pipeline-executions-stream"
  @base_params %{"pipelines_tab" => "executions"}
  @exchange_id "0199a1b2-0000-7000-8000-000000000001"

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    pipelines = %{
      order: PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "order-router"}),
      billing: PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: "billing-router"})
    }

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipelines: pipelines}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed(tenant, pipelines) do
    v1 = execute(tenant, pipelines.order, "https://orders.example.test/v1/resource")

    v2 =
      execute(tenant, pipelines.order, "https://orders.example.test/v2/items",
        success: false,
        exchange_id: @exchange_id
      )

    invoices = execute(tenant, pipelines.billing, "https://billing.example.net/invoices/1")

    %{v1: v1, v2: v2, invoices: invoices}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      e = seed(tenant, pipelines)

      session = visit(conn, @page)
      assert rows(session) == ids(e, [:invoices, :v2, :v1])

      session = within(session, @form, &fill_in(&1, "Pipeline Name", with: "order"))
      assert rows(session) == ids(e, [:v2, :v1])

      assert_url(session, "/pipelines",
        query_params: Map.put(@base_params, "pipelines_pipeline_name", "order")
      )

      session = within(session, @form, &fill_in(&1, "Host", with: "orders.example"))
      assert rows(session) == ids(e, [:v2, :v1])

      session = within(session, @form, &fill_in(&1, "Path", with: "v2"))
      assert rows(session) == ids(e, [:v2])

      session = within(session, @form, &fill_in(&1, "Exchange ID", with: @exchange_id))
      assert rows(session) == ids(e, [:v2])

      session = within(session, @form, &select(&1, "Status", option: "Success"))
      assert rows(session) == []

      session = within(session, @form, &select(&1, "Status", option: "Error"))
      assert rows(session) == ids(e, [:v2])

      assert_url(session, "/pipelines",
        query_params:
          Map.merge(@base_params, %{
            "pipelines_pipeline_name" => "order",
            "pipelines_host" => "orders.example",
            "pipelines_path" => "v2",
            "pipelines_exchange_id" => @exchange_id,
            "pipelines_status" => "error"
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      e = seed(tenant, pipelines)

      session = visit(conn, @page <> "&pipelines_pipeline_name=order&pipelines_status=error")
      assert rows(session) == ids(e, [:v2])

      session
      |> assert_has(~s(#{@form} input[name="pipelines_filters[pipeline_name]"][value="order"]))
      |> assert_has(~s(#{@form} select[name="pipelines_filters[status]"] option[selected]),
        text: "Error"
      )
    end

    test "Clear brings every row back and drops the params", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      e = seed(tenant, pipelines)

      session =
        conn
        |> visit(@page <> "&pipelines_pipeline_name=order&pipelines_path=v1")
        |> click_button(~s(#pipeline-executions-tab [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(e, [:invoices, :v2, :v1])
      assert_url(session, "/pipelines", query_params: @base_params)

      assert_has(session, ~s(#{@form} input[name="pipelines_filters[pipeline_name]"][value=""]))
    end
  end

  describe "pagination" do
    test "page 2 keeps the filter, survives a reload, and a filter change drops it", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      # Twenty per page: 21 order executions put exactly the oldest on page 2.
      [oldest | _] =
        for n <- 1..21, do: execute(tenant, pipelines.order, "https://orders.example.test/#{n}")

      execute(tenant, pipelines.billing, "https://billing.example.net/late")

      session =
        conn
        |> visit(@page)
        |> within(@form, &fill_in(&1, "Pipeline Name", with: "order"))
        |> click_button("Next")

      assert rows(session) == [oldest.id]

      filtered = Map.put(@base_params, "pipelines_pipeline_name", "order")

      session
      |> assert_has(~s(#{@form} input[name="pipelines_filters[pipeline_name]"][value="order"]))
      |> assert_url("/pipelines", query_params: Map.put(filtered, "pipelines_exec_page", "2"))

      # The page is in the URL, so a reload lands on it.
      paged = Map.put(filtered, "pipelines_exec_page", "2")
      reloaded = visit(conn, "/pipelines?" <> URI.encode_query(paged))
      assert rows(reloaded) == [oldest.id]
      assert_has(reloaded, "span", text: "Page 2")

      # A filter change re-queries from the top and drops it again.
      session = within(session, @form, &select(&1, "Status", option: "Success"))
      assert length(rows(session)) == 20

      assert_url(session, "/pipelines",
        query_params: Map.put(filtered, "pipelines_status", "success")
      )

      # So does Previous back to page 1.
      session = session |> click_button("Next") |> click_button("Previous")

      assert_url(session, "/pipelines",
        query_params: Map.put(filtered, "pipelines_status", "success")
      )
    end

    test "a page past the end shows the last page", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      [oldest | _] =
        for n <- 1..21, do: execute(tenant, pipelines.order, "https://orders.example.test/#{n}")

      session = conn |> visit(@page <> "&pipelines_exec_page=9") |> settle_path()

      assert rows(session) == [oldest.id]
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/pipelines",
        query_params: Map.put(@base_params, "pipelines_exec_page", "2")
      )
    end
  end

  describe "live executions" do
    test "only a live execution matching the filter is added", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      session = visit(conn, @page <> "&pipelines_pipeline_name=order")
      assert rows(session) == []

      match = execute(tenant, pipelines.order, "https://orders.example.test/live")
      miss = execute(tenant, pipelines.billing, "https://billing.example.net/live")

      push_live(session.view, StreamTypes.pipeline_executions(tenant.id), [
        {:pipeline_execution, miss},
        {:pipeline_execution, match}
      ])

      assert rows(session) == [match.id]
    end

    # The Status select offers "Error"; the live predicate once knew only
    # "failure", so a failed execution arriving under that filter crashed the
    # page.
    test "the Error status filters live executions too", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      session = visit(conn, @page)
      session = within(session, @form, &select(&1, "Status", option: "Error"))

      failed =
        execute(tenant, pipelines.order, "https://orders.example.test/fail", success: false)

      succeeded = execute(tenant, pipelines.order, "https://orders.example.test/ok")

      push_live(session.view, StreamTypes.pipeline_executions(tenant.id), [
        {:pipeline_execution, failed},
        {:pipeline_execution, succeeded}
      ])

      assert rows(session) == [failed.id]
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(executions, keys), do: Enum.map(keys, &Map.fetch!(executions, &1).id)

  defp execute(tenant, pipeline, url, opts \\ []) do
    PipelineFactory.insert_pipeline_execution(%{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      original_url: url,
      success: Keyword.get(opts, :success, true),
      exchange_id: Keyword.get(opts, :exchange_id),
      error_message: if(Keyword.get(opts, :success, true), do: nil, else: "upstream refused")
    })
  end
end
