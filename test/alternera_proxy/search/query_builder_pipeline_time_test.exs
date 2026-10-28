defmodule AlterneraProxy.Search.QueryBuilderPipelineTimeTest do
  @moduledoc """
  The pipelines' time in two halves, as the search sorts and filters on it:
  `pipeline_match_us` and `pipeline_execution_us`, calculations on
  `Proxy.HttpExchange` over the `pipeline_time` fact of `metadata`. Filtered
  in milliseconds like the response time, fractions included, and sorted
  by Ash like a column.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.TrafficQuery
  alias AlterneraProxy.Search.QueryBuilder
  alias AlterneraProxyWeb.Components.HttpExchangeComponents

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
       }},
      # A Request step waited 2.9ms on a call outside the proxy: in the
      # execution, left out of the whole.
      {"slow-outbound",
       %{
         applied_pipeline_ids: [Ecto.UUID.generate()],
         pipeline_evaluation_time_us: 3_020,
         metadata: %{
           "pipeline_time" => %{
             "match" => 20,
             "request" => 3_000,
             "response" => 5,
             "outbound" => 2_900
           }
         }
       }},
      # Outbound past the sum (a clock step between two readings) is capped
      # at it; a negative one counts as none, as the badge takes it.
      {"outbound-over",
       %{
         applied_pipeline_ids: [Ecto.UUID.generate()],
         pipeline_evaluation_time_us: 30,
         metadata: %{
           "pipeline_time" => %{
             "match" => 30,
             "request" => 100,
             "response" => 0,
             "outbound" => 500
           }
         }
       }},
      {"outbound-negative",
       %{
         applied_pipeline_ids: [Ecto.UUID.generate()],
         pipeline_evaluation_time_us: 15,
         metadata: %{
           "pipeline_time" => %{
             "match" => 15,
             "request" => 50,
             "response" => 0,
             "outbound" => -40
           }
         }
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
    # what its badge shows; the whole leaves outbound out.
    assert halves == %{
             "none" => {0, 3, 0},
             "legacy" => {40, 40, nil},
             "slow-response" => {1_010, 10, 1_000},
             "slow-match" => {2_005, 2_000, 5},
             "slow-outbound" => {125, 20, 3_005},
             "outbound-over" => {0, 30, 100},
             "outbound-negative" => {65, 15, 50}
           }
  end

  test "the whole is the badge's number, row by row", %{tenant: tenant} do
    rows =
      []
      |> built()
      |> Ash.Query.load([:pipeline_time_us, :metadata])
      |> Ash.read!(authorize?: false, tenant: tenant.id)

    for row <- rows, pieces = HttpExchangeComponents.pipeline_time_pieces(row), pieces do
      assert row.pipeline_time_us == HttpExchangeComponents.pipeline_time_total(pieces),
             "#{slug(row)}: SQL #{row.pipeline_time_us}"
    end
  end

  test "filters in milliseconds, fractions included", %{tenant: tenant} do
    assert matching(tenant, "pipeline_execution_us", "gte", "0.5") ==
             ["slow-outbound", "slow-response"]

    assert matching(tenant, "pipeline_execution_us", "gt", "0") ==
             [
               "outbound-negative",
               "outbound-over",
               "slow-match",
               "slow-outbound",
               "slow-response"
             ]

    assert matching(tenant, "pipeline_match_us", "gte", "1") == ["slow-match"]
    assert matching(tenant, "pipeline_match_us", "lt", "0.01") == ["none"]
    assert matching(tenant, "pipeline_time_us", "gte", "1.01") == ["slow-match", "slow-response"]

    assert matching(tenant, "pipeline_time_us", "gt", "0") == [
             "legacy",
             "outbound-negative",
             "slow-match",
             "slow-outbound",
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

    # outbound-over and none both come to 0: the id breaks the tie.
    assert sorted.(:pipeline_time_us) |> Enum.take(5) ==
             ["slow-match", "slow-response", "slow-outbound", "outbound-negative", "legacy"]

    assert sorted.(:pipeline_execution_us) ==
             [
               "legacy",
               "slow-outbound",
               "slow-response",
               "outbound-over",
               "outbound-negative",
               "slow-match",
               "none"
             ]

    assert sorted.(:pipeline_match_us) ==
             [
               "slow-match",
               "legacy",
               "outbound-over",
               "slow-outbound",
               "outbound-negative",
               "slow-response",
               "none"
             ]
  end
end
