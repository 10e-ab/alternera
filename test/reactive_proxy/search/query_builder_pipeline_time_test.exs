defmodule ReactiveProxy.Search.QueryBuilderPipelineTimeTest do
  @moduledoc """
  The pipelines' time in two halves, as the search sorts and filters on it:
  `pipeline_match_us` and `pipeline_execution_us`, calculations on
  `Proxy.HttpExchange` over the `pipeline_time` fact of `metadata`. Filtered
  in milliseconds like the response time, fractions included, and sorted
  by Ash like a column.
  """

  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.TrafficQuery
  alias ReactiveProxy.Search.QueryBuilder

  setup do
    tenant = create_tenant()

    rows = [
      # No pipeline applied: the engine's window is all match, no execution.
      {"none", %{pipeline_evaluation_time_us: 3}},
      # Recorded with pipelines before `pipeline_time` existed: the window
      # is the match as far as is known, the execution is unknown.
      {"legacy",
       %{applied_pipeline_ids: [Ecto.UUID.generate()], pipeline_evaluation_time_us: 40}},
      {"slow-response",
       %{
         applied_pipeline_ids: [Ecto.UUID.generate()],
         pipeline_evaluation_time_us: 110,
         metadata: %{"pipeline_time" => %{"match" => 10, "request" => 100, "response" => 900}}
       }},
      {"slow-match",
       %{
         applied_pipeline_ids: [Ecto.UUID.generate()],
         pipeline_evaluation_time_us: 2_000,
         metadata: %{"pipeline_time" => %{"match" => 2_000, "request" => 0, "response" => 5}}
       }}
    ]

    for {slug, extra} <- rows do
      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            method: "GET",
            url: "https://example.com/#{slug}",
            status_code: 200,
            requested_at: DateTime.utc_now(),
            response_time_us: 1_000,
            client_ip: "127.0.0.1"
          },
          extra
        )
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)
    end

    %{tenant: tenant}
  end

  defp built(conditions) do
    {:ok, built} =
      QueryBuilder.build_query(
        QueryBuilder.search_stored_values(HttpExchange),
        %{"combinator" => "and", "conditions" => conditions}
      )

    TrafficQuery.all_history(built, "test assertion: every seeded row")
  end

  defp slug(exchange), do: exchange.url |> String.split("/") |> List.last()

  defp matching(tenant, field, operator, value) do
    [%{"field" => field, "operator" => operator, "value" => value, "enabled" => true}]
    |> built()
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&slug/1)
    |> Enum.sort()
  end

  test "both fields are offered by the picker, labelled in milliseconds" do
    fields = QueryBuilder.supported_fields()

    assert fields["pipeline_time_us"].label == "Pipeline Time (ms)"
    assert fields["pipeline_match_us"].label == "Pipeline Match Time (ms)"
    assert fields["pipeline_execution_us"].label == "Pipeline Execution Time (ms)"
  end

  test "each row's whole and halves", %{tenant: tenant} do
    halves =
      []
      |> built()
      |> Ash.Query.load([:pipeline_time_us, :pipeline_match_us, :pipeline_execution_us])
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Map.new(
        &{slug(&1), {&1.pipeline_time_us, &1.pipeline_match_us, &1.pipeline_execution_us}}
      )

    # Whole, match, execution. A legacy row's whole is the engine's window,
    # what its badge shows.
    assert halves == %{
             "none" => {0, 3, 0},
             "legacy" => {40, 40, nil},
             "slow-response" => {1_010, 10, 1_000},
             "slow-match" => {2_005, 2_000, 5}
           }
  end

  test "filters in milliseconds, fractions included", %{tenant: tenant} do
    assert matching(tenant, "pipeline_execution_us", "gte", "0.5") == ["slow-response"]
    assert matching(tenant, "pipeline_execution_us", "gt", "0") == ["slow-match", "slow-response"]
    assert matching(tenant, "pipeline_match_us", "gte", "1") == ["slow-match"]
    assert matching(tenant, "pipeline_match_us", "lt", "0.01") == ["none"]
    assert matching(tenant, "pipeline_time_us", "gte", "1.01") == ["slow-match", "slow-response"]

    assert matching(tenant, "pipeline_time_us", "gt", "0") == [
             "legacy",
             "slow-match",
             "slow-response"
           ]
  end

  test "sorts like a column, an unknown time first on desc as Postgres puts it",
       %{tenant: tenant} do
    sorted = fn field ->
      []
      |> built()
      |> Ash.Query.sort([{field, :desc}, {:id, :desc}])
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.map(&slug/1)
    end

    assert sorted.(:pipeline_time_us) == ["slow-match", "slow-response", "legacy", "none"]
    assert sorted.(:pipeline_execution_us) == ["legacy", "slow-response", "slow-match", "none"]
    assert sorted.(:pipeline_match_us) == ["slow-match", "legacy", "slow-response", "none"]
  end
end
