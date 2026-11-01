defmodule AlterneraProxy.Pipelines.LinkedExchangeSnapshotTest do
  @moduledoc """
  A pipeline keeps a copy of its linked exchange
  (`linked_exchange_snapshot`, `Changes.SnapshotLinkedExchange`): taken
  whenever `source_exchange_id` is set or changed, cleared with it, left
  alone otherwise. The migration's backfill builds the same copy in SQL;
  the two are compared here on the same exchange. A body the copy cut is
  reported skipped by the preview, not previewed as if whole.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.ExchangeSnapshot
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo

  @migration AlterneraProxy.Repo.Migrations.AddPipelineLinkedExchangeSnapshot
  @migration_file "priv/repo/migrations/20261006093219_add_pipeline_linked_exchange_snapshot.exs"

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

  describe "the migration's SQL" do
    test "builds the same copy as ExchangeSnapshot.build_for_pipeline/1", %{tenant: tenant} do
      # Over the cap, with a three-byte character across the 64 KB line, so
      # both cuts must back off to the character's start.
      long = String.duplicate("a", 65_535) <> "€" <> "tail"

      exchange =
        exchange(tenant, %{
          response_text_body: long,
          response_body_size: byte_size(long),
          request_text_body: nil,
          request_binary_body: <<0, 1, 2>>,
          request_storage_type: :inline_binary,
          request_body_size: 3,
          request_is_truncated: nil,
          response_body_decompressed: true,
          original_request: %{
            "method" => "POST",
            "url" => "https://copy.example.test/orders",
            "headers" => %{"x-a" => ["1", "2"]}
          },
          response_headers: %{"content-type" => "text/plain", "set-cookie" => ["a=1", "b=2"]}
        })

      Repo.query!(
        "UPDATE http_exchanges SET rewritten_bodies = $3 WHERE tenant_id = $1 AND id = $2",
        [
          Ecto.UUID.dump!(tenant.id),
          Ecto.UUID.dump!(exchange.id),
          %{
            "response" => %{
              "storage_type" => "inline_text",
              "text" => long,
              "size" => byte_size(long),
              "content_type" => "text/plain"
            },
            "request" => %{
              "storage_type" => "file",
              "file_path" => "/nowhere/body.bin",
              "size" => 70_000,
              "content_type" => "application/octet-stream"
            }
          }
        ]
      )

      pipeline = pipeline(tenant)

      Repo.query!(
        "UPDATE pipelines SET source_exchange_id = $2 WHERE id = $1",
        [Ecto.UUID.dump!(pipeline.id), Ecto.UUID.dump!(exchange.id)]
      )

      reread = Ash.get!(HttpExchange, exchange.id, authorize?: false, tenant: tenant.id)

      elixir =
        reread |> ExchangeSnapshot.build_for_pipeline() |> Jason.encode!() |> Jason.decode!()

      %{rows: [[sql]]} =
        Repo.query!(
          "SELECT s.snapshot FROM (#{snapshot_select_sql()}) AS s WHERE s.pipeline_id = $1",
          [Ecto.UUID.dump!(pipeline.id)]
        )

      assert sql == elixir

      # The cut ends before the euro sign, on a whole character.
      assert byte_size(elixir["response_text_body"]) == 65_535
      assert elixir["response_is_truncated"] == true
      assert elixir["request_storage_type"] == "not_copied"
      assert elixir["rewritten_bodies"]["response"]["truncated"] == true
      assert elixir["rewritten_bodies"]["request"]["storage_type"] == "not_copied"
      refute Map.has_key?(elixir["rewritten_bodies"]["request"], "file_path")
    end

    test "skips a pipeline whose exchange is no longer stored", %{tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant, %{source_exchange_id: exchange.id})
      delete_exchange(exchange)

      %{rows: rows} =
        Repo.query!(
          "SELECT s.pipeline_id FROM (#{snapshot_select_sql()}) AS s WHERE s.pipeline_id = $1",
          [Ecto.UUID.dump!(pipeline.id)]
        )

      assert rows == []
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

  # The migration's SELECT, from the migration module, loaded from its file
  # when this VM has not loaded it (the migrations ran in another VM).
  # `Code.require_file/1` loads a file once, however many tests ask.
  defp snapshot_select_sql do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@migration_file)
    # The module is not known when this file compiles: built at run time,
    # so the compiler does not check the call against it.
    migration = Module.concat([to_string(@migration)])
    migration.snapshot_select_sql()
  end
end
