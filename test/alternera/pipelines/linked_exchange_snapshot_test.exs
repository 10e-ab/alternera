defmodule Alternera.Pipelines.LinkedExchangeSnapshotTest do
  @moduledoc """
  A pipeline keeps a copy of its linked exchange
  (`linked_exchange_snapshot`, `Changes.SnapshotLinkedExchange`): taken
  whenever `source_exchange_id` is set or changed, cleared with it, left
  alone otherwise. A body the copy cut is reported skipped by the preview,
  not previewed as if whole.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Repo

  setup do
    {:ok, tenant: create_tenant(%{name: "S#{System.unique_integer([:positive])}"})}
  end

  defp exchange(tenant, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "POST",
          url: "https://copy.example.test/orders?page=2",
          status_code: 201,
          client_ip: "127.0.0.1",
          request_headers: %{"content-type" => "application/json"},
          response_headers: %{"content-type" => "application/json"},
          request_text_body: ~s({"qty":1}),
          request_body_size: 9,
          request_storage_type: :inline_text,
          request_content_type: "application/json",
          response_text_body: ~s({"ok":true}),
          response_body_size: 11,
          response_storage_type: :inline_text,
          response_content_type: "application/json",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Copy #{System.unique_integer([:positive])}",
          host_pattern: "copy.example.test"
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!()
  end

  defp update_pipeline(pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false)
    |> Ash.update!()
  end

  defp stored(pipeline) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.select([
      :source_exchange_id,
      :linked_exchange_snapshot,
      :linked_exchange_snapshot_at
    ])
    |> Ash.read_one!(authorize?: false, tenant: pipeline.tenant_id)
  end

  describe "taking the copy" do
    test "create_from_exchange copies the exchange it is made from", %{tenant: tenant} do
      exchange = exchange(tenant)

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(:create_from_exchange, %{exchange_id: exchange.id},
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!()

      copy = stored(pipeline)
      assert copy.source_exchange_id == exchange.id
      assert copy.linked_exchange_snapshot["exchange_id"] == exchange.id
      assert copy.linked_exchange_snapshot["request_text_body"] == ~s({"qty":1})
      assert copy.linked_exchange_snapshot["request_storage_type"] == "inline_text"
      assert %DateTime{} = copy.linked_exchange_snapshot_at
    end

    test ":create with a linked exchange copies it", %{tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant, %{source_exchange_id: exchange.id})

      assert stored(pipeline).linked_exchange_snapshot["url"] == exchange.url
    end

    test ":create without a link, or with an id the tenant did not record, keeps no copy",
         %{tenant: tenant} do
      assert stored(pipeline(tenant)).linked_exchange_snapshot == nil

      unknown = pipeline(tenant, %{source_exchange_id: Ecto.UUID.generate()})
      assert %{linked_exchange_snapshot: nil, linked_exchange_snapshot_at: nil} = stored(unknown)
    end

    test "an update that links another exchange replaces the copy; clearing clears it",
         %{tenant: tenant} do
      first = exchange(tenant, %{url: "https://copy.example.test/first"})
      second = exchange(tenant, %{url: "https://copy.example.test/second"})
      pipeline = pipeline(tenant, %{source_exchange_id: first.id})

      pipeline = update_pipeline(pipeline, %{source_exchange_id: second.id})
      assert stored(pipeline).linked_exchange_snapshot["exchange_id"] == second.id

      pipeline = update_pipeline(pipeline, %{source_exchange_id: nil})
      assert %{linked_exchange_snapshot: nil, linked_exchange_snapshot_at: nil} = stored(pipeline)
    end

    test "an update that leaves the link alone leaves the copy alone", %{tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant, %{source_exchange_id: exchange.id})
      before = stored(pipeline)

      # Gone from the traffic store: the copy must survive an unrelated save.
      delete_exchange(exchange)
      update_pipeline(pipeline, %{name: "Renamed #{System.unique_integer([:positive])}"})

      after_save = stored(pipeline)
      assert after_save.linked_exchange_snapshot == before.linked_exchange_snapshot
      assert after_save.linked_exchange_snapshot_at == before.linked_exchange_snapshot_at
    end

    test "the copy is not in the pipeline's version history", %{tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      update_pipeline(pipeline, %{source_exchange_id: exchange.id})

      versions =
        Pipeline.Version
        |> Ash.Query.filter(version_source_id == ^pipeline.id)
        |> Ash.read!(authorize?: false, tenant: tenant.id)

      assert versions != []

      for version <- versions do
        refute Map.has_key?(version.changes, "linked_exchange_snapshot")
        refute Map.has_key?(version.changes, "linked_exchange_snapshot_at")
      end
    end
  end

  test "the preview reports a body the copy cut as skipped, not as whole", %{tenant: tenant} do
    long = ~s({"a":") <> String.duplicate("x", 70_000) <> ~s("})

    exchange =
      exchange(tenant, %{response_text_body: long, response_body_size: byte_size(long)})

    copy = ExchangeSnapshot.build_for_pipeline(exchange)

    pipeline = %{
      id: nil,
      name: "p",
      tenant_id: tenant.id,
      host_pattern: "copy.example.test",
      conditions: [],
      on_send:
        "response"
        |> PipelineFactory.side_steps([
          %{"type" => "body", "action" => "append", "value" => "!"}
        ])
        |> PipelineFactory.sections_from()
        |> Map.fetch!(:on_send)
    }

    result =
      Preview.run(pipeline, ExchangeSnapshot.as_exchange(copy, tenant.id),
        body_transformations_enabled: true,
        body_cap: 1_000_000
      )

    assert {:skipped, reason} = result.bodies.response
    assert reason =~ "only in part"
  end

  defp delete_exchange(exchange) do
    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
      Ecto.UUID.dump!(exchange.tenant_id),
      Ecto.UUID.dump!(exchange.id)
    ])
  end

  test "the copy keeps which draft answered the exchange", %{tenant: tenant} do
    fact = %{"ran" => "draft", "request_id" => "r", "reference" => "r", "base" => "saved"}
    ran = exchange(tenant, %{metadata: %{"draft" => fact}})
    copy = ran |> ExchangeSnapshot.build_for_pipeline() |> Jason.encode!() |> Jason.decode!()
    kept = ExchangeSnapshot.as_exchange(copy, tenant.id)

    assert %{ran: "draft", request_id: "r", base: "saved"} =
             ExchangeMetadata.get(kept.metadata, :draft)

    plain = tenant |> exchange() |> ExchangeSnapshot.build_for_pipeline()
    plain = ExchangeSnapshot.as_exchange(plain, tenant.id)
    assert ExchangeMetadata.get(plain.metadata, :draft) == nil
  end
end
