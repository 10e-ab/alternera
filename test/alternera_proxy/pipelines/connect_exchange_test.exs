defmodule AlterneraProxy.Pipelines.ConnectExchangeTest do
  @moduledoc """
  Connecting a pipeline to an exchange (`Pipeline`'s `:connect_exchange`):
  stored at once, no revision, and with a copy holding the recording, so a
  preview reads the same once the traffic is deleted.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.ExchangeExecutions
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Proxy.HttpExchange

  setup do
    tenant = create_tenant(%{name: "C#{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://connect.example.test/a",
        status_code: 200,
        client_ip: "127.0.0.1",
        request_headers: %{},
        response_headers: %{},
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Connect #{System.unique_integer([:positive])}",
          host_pattern: "connect.example.test"
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!()

    {:ok, tenant: tenant, exchange: exchange, pipeline: pipeline}
  end

  defp connect(pipeline, exchange_id) do
    pipeline
    |> Ash.Changeset.for_update(
      :connect_exchange,
      %{source_exchange_id: exchange_id},
      authorize?: false
    )
    |> Ash.update()
  end

  defp copy(pipeline) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.select([:source_exchange_id, :linked_exchange_snapshot])
    |> Ash.read_one!(authorize?: false, tenant: pipeline.tenant_id)
  end

  defp versions(pipeline) do
    Pipeline.Version
    |> Ash.Query.filter(version_source_id == ^pipeline.id)
    |> Ash.read!(authorize?: false, tenant: pipeline.tenant_id)
  end

  test "stores the connection with no revision and no version", %{
    pipeline: pipeline,
    exchange: exchange
  } do
    before = length(versions(pipeline))

    assert {:ok, connected} = connect(pipeline, exchange.id)

    assert connected.revision == pipeline.revision
    assert length(versions(pipeline)) == before
    assert copy(pipeline).source_exchange_id == exchange.id
  end

  test "refuses an exchange the tenant did not record", %{pipeline: pipeline} do
    assert {:error, _refused} = connect(pipeline, Ecto.UUID.generate())
    assert copy(pipeline).source_exchange_id == nil
  end

  test "the copy gives back every pipeline's execution on the exchange", %{
    tenant: tenant,
    pipeline: pipeline,
    exchange: exchange
  } do
    steps = [
      %{
        "id" => "tag",
        "plugin" => "rewrite",
        "outcome" => "applied",
        "vars" => %{"seen" => "yes"}
      }
    ]

    execution =
      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id,
        summary: %{"format" => 2, "pipeline_order" => 0, "steps" => steps}
      })

    assert {:ok, _connected} = connect(pipeline, exchange.id)

    snapshot = copy(pipeline).linked_exchange_snapshot
    assert [restored] = ExchangeSnapshot.as_executions(snapshot)

    assert restored.id == execution.id
    assert restored.pipeline_id == pipeline.id
    assert restored.pipeline == %{id: nil, name: pipeline.name, priority: pipeline.priority}
    assert restored.summary["steps"] == steps
    assert %DateTime{} = restored.inserted_at

    # What the preview's inputs read off the store, it reads off the copy.
    assert %{} = PreviewInputs.of_executions([restored], pipeline.id, 0)

    # The pipeline is no traffic: the copy's execution carries it as stored.
    assert [%{pipeline: %Pipeline{id: id}}] =
             ExchangeExecutions.from_copy(snapshot, AlterneraProxy.SystemActor.new(), tenant.id)

    assert id == pipeline.id
  end

  test "a copy without a recording gives none" do
    assert ExchangeSnapshot.as_executions(%{"exchange_id" => "x"}) == []
    assert ExchangeSnapshot.recorded_outputs(%{"exchange_id" => "x"}, %{id: "p"}) == %{}
  end

  test "a saved output goes before the copy's call output" do
    copy = %{"recorded_outputs" => %{"p" => %{"call" => %{"a" => 1}, "other" => %{"b" => 2}}}}
    pipeline = %{id: "p", step_outputs: %{"call" => %{}}}

    assert ExchangeSnapshot.recorded_outputs(copy, pipeline) ==
             %{"p" => %{"other" => %{"b" => 2}}}
  end
end
