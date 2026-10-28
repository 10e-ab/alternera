defmodule AlterneraProxyWeb.PipelinesLive.ExecutionsTabFilterOracleTest do
  @moduledoc """
  The pipeline executions tab writes every filter twice: as an Ash query
  (`apply_filters/2`) for the rows it lists, and as a predicate
  (`execution_passes_filters?/2`) for executions arriving live. When the two
  drift the table shows one set of rows until the next reload and a different
  set afterwards.

  The predicate is private, so this compares the rows a cold `live/2` renders
  against the rows left after the same executions are pushed at a mounted
  view.

  ## Ordering

  Unlike the monitor's oracles, the rows are NOT deleted before the live view
  is pushed at: `load_execution_with_pipeline/3` re-reads the execution from the
  database to load its pipeline, so a live row only renders while its row exists.
  The live view is mounted *before* the executions are created instead, which
  leaves its table empty until the push.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest
  import AlterneraProxy.FilterGenerators
  import AlterneraProxy.TestHelpers
  import AlterneraProxyWeb.ListHelpers

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.StreamTypes

  @table "#pipeline-executions-stream"
  @page "/pipelines"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Pipeline Executions Oracle User",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    pipelines =
      Enum.map(pipeline_execution_pipeline_names(), fn name ->
        PipelineFactory.insert_pipeline(%{tenant_id: tenant.id, name: name})
      end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipelines: pipelines}
  end

  property "listed and live executions agree for any filter", %{
    conn: conn,
    tenant: tenant,
    pipelines: pipelines
  } do
    stream = StreamTypes.pipeline_executions(tenant.id)

    check all(
            rows <-
              list_of(pipeline_execution_gen(length(pipelines)), min_length: 6, max_length: 12),
            filters <- pipeline_execution_filters_gen(),
            max_runs: oracle_max_runs(20)
          ) do
      delete_pipeline_executions(tenant)

      query_string = encode_pipeline_execution_filters(filters)

      # Mounted while the tenant has no executions, so its table starts empty
      # and everything it ends up showing arrived over the stream.
      {:ok, live_view, _html} = live(conn, @page <> "?" <> query_string)
      assert visible_row_ids(live_view, @table) == []

      records =
        Enum.map(rows, fn %{pipeline_index: index, attrs: attrs} ->
          pipeline = Enum.at(pipelines, index)

          PipelineFactory.insert_pipeline_execution(
            Map.merge(attrs, %{tenant_id: tenant.id, pipeline_id: pipeline.id})
          )
        end)

      push_live(live_view, stream, Enum.map(records, &{:pipeline_execution, &1}))
      live_set = MapSet.new(visible_row_ids(live_view, @table))

      {:ok, query_view, _html} = live(conn, @page <> "?" <> query_string)
      listed = MapSet.new(visible_row_ids(query_view, @table))

      assert listed == live_set, difference_message(listed, live_set, filters, records)

      record_coverage(listed, rows)
    end

    {matched, dropped} = coverage()

    assert matched > 0, "no generated filter matched any generated execution"

    assert dropped > 0,
           "every generated filter matched every generated execution; nothing is narrowing"
  end

  # The property compares the two sides against each other, so it cannot see a
  # mistake they share — and a custom range was one: it was collapsed to a
  # duration and re-anchored at now. These pin it as an absolute window.
  # The fallback here was 5 minutes, not 60.
  describe "a custom time range" do
    defp custom_range(from_offset, to_offset) do
      now = DateTime.utc_now()

      [
        {"pipelines_tab", "executions"},
        {"time_range", "custom"},
        {"pipelines_date_from", local_minute(now, from_offset)},
        {"pipelines_date_to", local_minute(now, to_offset)}
      ]
      |> URI.encode_query()
    end

    defp local_minute(now, minutes) do
      now
      |> DateTime.add(minutes, :minute)
      |> DateTime.to_naive()
      |> NaiveDateTime.to_iso8601()
      |> String.slice(0, 16)
    end

    defp an_execution(tenant, pipelines) do
      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: hd(pipelines).id,
        original_url: "https://orders.example.test/v1/resource"
      })
    end

    test "excludes an execution outside it, even when the range is five minutes long", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      an_execution(tenant, pipelines)

      # Yesterday, and exactly as long as the old fallback: under the duration
      # behaviour this was indistinguishable from "the last five minutes".
      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 5, -24 * 60))

      assert visible_row_ids(view, @table) == []
    end

    test "includes an execution inside it", %{conn: conn, tenant: tenant, pipelines: pipelines} do
      execution = an_execution(tenant, pipelines)

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-60, 60))

      assert visible_row_ids(view, @table) == [execution.id]
    end

    test "excludes an execution before the range starts", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      an_execution(tenant, pipelines)

      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(60, 120))

      assert visible_row_ids(view, @table) == []
    end

    test "keeps a live execution out of a range that has already ended", %{
      conn: conn,
      tenant: tenant,
      pipelines: pipelines
    } do
      stream = StreamTypes.pipeline_executions(tenant.id)
      {:ok, view, _html} = live(conn, @page <> "?" <> custom_range(-24 * 60 - 5, -24 * 60))

      execution = an_execution(tenant, pipelines)
      push_live(view, stream, [{:pipeline_execution, execution}])

      assert visible_row_ids(view, @table) == []
    end
  end

  defp delete_pipeline_executions(tenant) do
    import Ecto.Query, only: [from: 2]

    AlterneraProxy.Repo.delete_all(
      from(e in "pipeline_executions",
        where: e.tenant_id == type(^tenant.id, :binary_id)
      )
    )

    :ok
  end

  @coverage_key :pipeline_execution_oracle_coverage

  defp record_coverage(listed, rows) do
    {matched, dropped} = coverage()

    Process.put(
      @coverage_key,
      {matched + MapSet.size(listed), dropped + length(rows) - MapSet.size(listed)}
    )
  end

  defp coverage, do: Process.get(@coverage_key, {0, 0})

  defp difference_message(listed, live_set, filters, records) do
    only_listed = MapSet.difference(listed, live_set)
    only_live = MapSet.difference(live_set, listed)
    by_id = Map.new(records, &{&1.id, &1})

    """
    listed and live row sets disagree.

    filter:
    #{inspect(filters, pretty: true)}

    only in the list (#{MapSet.size(only_listed)}):
    #{describe_rows(only_listed, by_id)}
    only in the live table (#{MapSet.size(only_live)}):
    #{describe_rows(only_live, by_id)}
    """
  end

  defp describe_rows(ids, by_id) do
    ids
    |> Enum.map(fn id ->
      case Map.fetch(by_id, id) do
        {:ok, execution} ->
          "  #{id} #{execution.method} #{execution.original_url}" <>
            " success=#{execution.success} exchange=#{inspect(execution.exchange_id)}"

        :error ->
          "  #{id} (not one of this run's executions)"
      end
    end)
    |> case do
      [] -> "  (none)"
      lines -> Enum.join(lines, "\n")
    end
  end
end
