defmodule AlterneraProxy.Proxy.HttpExchangePipelinePhaseCalcsTest do
  @moduledoc """
  `pipeline_request_us`, `pipeline_response_us`, `pipeline_reductions` and
  `test_kind` read the `pipeline_time` and `test_kind` facts of an exchange's metadata in SQL, so
  a Search column can show them and the query sort by them.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers
  require Ash.Query

  alias AlterneraProxy.Proxy.HttpExchange

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp exchange(tenant, attrs) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://phases.example.test/",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp loaded(tenant, exchange) do
    HttpExchange
    |> Ash.Query.filter(id == ^exchange.id)
    |> Ash.Query.load([
      :pipeline_request_us,
      :pipeline_response_us,
      :pipeline_reductions,
      :test_kind
    ])
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
  end

  test "read the phases of the pipeline_time fact, and the test kind", %{tenant: tenant} do
    row =
      exchange(tenant, %{
        applied_pipeline_ids: [Ecto.UUID.generate()],
        metadata: %{
          "pipeline_time" => %{
            "match" => 5,
            "request" => 120,
            "response" => 30,
            "reductions" => 4_200
          },
          "test_kind" => "spy"
        }
      })

    assert %{
             pipeline_request_us: 120,
             pipeline_response_us: 30,
             pipeline_reductions: 4_200,
             test_kind: "spy"
           } = loaded(tenant, row)
  end

  test "are 0 without pipelines and nil for a row with pipelines but no fact", %{tenant: tenant} do
    none = exchange(tenant, %{})

    old =
      exchange(tenant, %{
        applied_pipeline_ids: [Ecto.UUID.generate()],
        pipeline_evaluation_time_us: 40
      })

    # A row whose `pipeline_time` predates its `reductions` piece.
    timed =
      exchange(tenant, %{
        applied_pipeline_ids: [Ecto.UUID.generate()],
        metadata: %{"pipeline_time" => %{"match" => 1, "request" => 2, "response" => 3}}
      })

    assert %{
             pipeline_request_us: 0,
             pipeline_response_us: 0,
             pipeline_reductions: 0,
             test_kind: nil
           } = loaded(tenant, none)

    assert %{pipeline_request_us: nil, pipeline_response_us: nil, pipeline_reductions: nil} =
             loaded(tenant, old)

    assert %{pipeline_request_us: 2, pipeline_reductions: nil} = loaded(tenant, timed)
  end

  test "sort a query", %{tenant: tenant} do
    pipeline = [Ecto.UUID.generate()]

    slow =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => %{"match" => 1, "request" => 1, "response" => 900}}
      })

    fast =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => %{"match" => 1, "request" => 1, "response" => 9}}
      })

    ids =
      HttpExchange
      |> Ash.Query.filter(id in [^slow.id, ^fast.id])
      |> Ash.Query.sort(pipeline_response_us: :desc)
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.map(& &1.id)

    assert ids == [slow.id, fast.id]
  end

  test "pipeline_outbound_us sorts a query", %{tenant: tenant} do
    pipeline = [Ecto.UUID.generate()]

    waited =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => %{"request" => 900, "outbound" => 800}}
      })

    local =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => %{"request" => 900, "outbound" => 0}}
      })

    ids =
      HttpExchange
      |> Ash.Query.filter(id in [^waited.id, ^local.id])
      |> Ash.Query.sort(pipeline_outbound_us: :desc)
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.map(& &1.id)

    assert ids == [waited.id, local.id]
  end

  test "sort a query by reductions", %{tenant: tenant} do
    pipeline = [Ecto.UUID.generate()]
    time = %{"match" => 1, "request" => 1, "response" => 1}

    heavy =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => Map.put(time, "reductions", 90_000)}
      })

    light =
      exchange(tenant, %{
        applied_pipeline_ids: pipeline,
        metadata: %{"pipeline_time" => Map.put(time, "reductions", 900)}
      })

    ids =
      HttpExchange
      |> Ash.Query.filter(id in [^heavy.id, ^light.id])
      |> Ash.Query.sort(pipeline_reductions: :desc)
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.map(& &1.id)

    assert ids == [heavy.id, light.id]
  end
end
