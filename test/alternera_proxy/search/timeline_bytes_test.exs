defmodule AlterneraProxy.Search.TimelineBytesTest do
  use AlterneraProxy.DataCase, async: true

  import Ecto.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.WebSocketMessage
  alias AlterneraProxy.Search.TimelineBytes

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{name: "Bytes Timeline Test Tenant"})
      |> Ash.create(authorize?: false)

    session = ListFixtures.create_ws_session(tenant)

    %{tenant: tenant, session: session}
  end

  describe "load_timeline_batch/2" do
    test "returns count, avg, max and total payload bytes per bucket",
         %{tenant: tenant, session: session} do
      # Two whole-hour buckets, aligned so each message lands in a known one.
      # `to` sits at the end of the second bucket; `from` at the start of the first.
      bucket_b = hour_floor(DateTime.add(DateTime.utc_now(), -2, :hour))
      bucket_a = DateTime.add(bucket_b, -1, :hour)
      from = bucket_a
      to = DateTime.add(bucket_b, 3600, :second)

      # Bucket A: 100 + 300 bytes
      create_message(tenant, session, DateTime.add(bucket_a, 10, :minute), 100)
      create_message(tenant, session, DateTime.add(bucket_a, 20, :minute), 300)
      # Bucket B: one 1500-byte message
      create_message(tenant, session, DateTime.add(bucket_b, 30, :minute), 1500)

      request = build_request(tenant, from, to, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBytes.load_timeline_batch/2)

      by_start = Map.new(buckets, &{&1.bucket_start, &1})

      assert Enum.sum(Enum.map(buckets, & &1.count)) == 3

      a = Map.fetch!(by_start, bucket_a)
      assert a.count == 2
      assert_in_delta a.avg_payload_size, 200.0, 0.01
      assert a.max_payload_size == 300
      assert a.total_payload_size == 400

      b = Map.fetch!(by_start, bucket_b)
      assert b.count == 1
      assert_in_delta b.avg_payload_size, 1500.0, 0.01
      assert b.max_payload_size == 1500
      assert b.total_payload_size == 1500
    end

    test "returns zeros for an empty bucket", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBytes.load_timeline_batch/2)

      assert buckets != []
      assert Enum.all?(buckets, &(&1.count == 0))
      assert Enum.all?(buckets, &(&1.avg_payload_size == 0.0))
      assert Enum.all?(buckets, &(&1.max_payload_size == 0))
      assert Enum.all?(buckets, &(&1.total_payload_size == 0))
    end

    test "treats nil payload_size as 0 via coalesce", %{tenant: tenant, session: session} do
      bucket = hour_floor(DateTime.add(DateTime.utc_now(), -2, :hour))
      from = bucket
      to = DateTime.add(bucket, 3600, :second)

      create_message(tenant, session, DateTime.add(bucket, 10, :minute), nil)
      create_message(tenant, session, DateTime.add(bucket, 20, :minute), 50)

      request = build_request(tenant, from, to, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBytes.load_timeline_batch/2)

      b = Enum.find(buckets, &(&1.bucket_start == bucket))
      assert b.count == 2
      assert_in_delta b.avg_payload_size, 25.0, 0.01
      assert b.max_payload_size == 50
      assert b.total_payload_size == 50
    end

    test "only counts the tenant in the base query", %{tenant: tenant, session: session} do
      {:ok, other_tenant} =
        AlterneraProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Other Bytes Tenant"})
        |> Ash.create(authorize?: false)

      other_session = ListFixtures.create_ws_session(other_tenant)

      bucket = hour_floor(DateTime.add(DateTime.utc_now(), -2, :hour))
      from = bucket
      to = DateTime.add(bucket, 3600, :second)

      create_message(tenant, session, DateTime.add(bucket, 10, :minute), 100)
      create_message(other_tenant, other_session, DateTime.add(bucket, 10, :minute), 9_999)

      request = build_request(tenant, from, to, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBytes.load_timeline_batch/2)

      b = Enum.find(buckets, &(&1.bucket_start == bucket))
      assert b.count == 1
      assert b.max_payload_size == 100
      assert b.total_payload_size == 100
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Helpers
  # ──────────────────────────────────────────────────────────────────────────

  defp hour_floor(dt) do
    unix = DateTime.to_unix(dt)
    DateTime.from_unix!(div(unix, 3600) * 3600)
  end

  # The LiveView hands the timeline a base query on websocket_messages; the
  # default base query in Timeline targets http_exchanges, so every request
  # here must carry one.
  defp build_request(tenant, from, to, resolution) do
    {:ok, tenant_id_binary} = Ecto.UUID.dump(tenant.id)
    from_id = UUIDv7.from_datetime(from)
    to_id = UUIDv7.upper_bound(to)

    base_query =
      from(m in "websocket_messages",
        where: m.tenant_id == ^tenant_id_binary,
        where: m.id >= type(^from_id, :binary_id),
        where: m.id <= type(^to_id, :binary_id)
      )

    %{
      tenant_id: tenant.id,
      from: from,
      to: to,
      resolution: resolution,
      filters: nil,
      base_query: base_query
    }
  end

  # Exhaust all batches for a request, returning {all_buckets, nil}.
  defp exhaust_batches(request, load_fn, continuation \\ nil, acc \\ []) do
    case load_fn.(request, continuation) do
      {:ok, buckets, nil} -> {Enum.reverse(buckets ++ acc), nil}
      {:ok, buckets, next} -> exhaust_batches(request, load_fn, next, buckets ++ acc)
    end
  end

  # `ListFixtures.create_ws_message/3` cannot place a row in a chosen bucket:
  # the timeline bounds on the UUIDv7 id, which that fixture leaves to the
  # resource. This forces the id from `at` so a message lands where the test
  # says, the same way the satellites test forces HttpExchange ids.
  defp create_message(tenant, session, at, payload_size) do
    id = AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(at)
    text = "payload"

    attrs = %{
      session_id: session.id,
      direction: "client_to_server",
      message_type: "text",
      opcode: 1,
      payload_size: payload_size,
      payload_text: text,
      payload_preview: text,
      sequence_number: System.unique_integer([:positive, :monotonic]),
      timestamp: at
    }

    WebSocketMessage
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.force_change_attribute(:id, id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
