defmodule AlterneraProxy.Search.TimelineTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Search.Timeline

  describe "bucket_duration_seconds/1" do
    test "returns correct duration for each resolution" do
      assert Timeline.bucket_duration_seconds(:one_second) == 1
      assert Timeline.bucket_duration_seconds(:seconds) == 10
      assert Timeline.bucket_duration_seconds(:minutes) == 60
      assert Timeline.bucket_duration_seconds(:ten_minutes) == 600
      assert Timeline.bucket_duration_seconds(:hours) == 3600
      assert Timeline.bucket_duration_seconds(:four_hours) == 14_400
      assert Timeline.bucket_duration_seconds(:days) == 86_400
    end
  end

  describe "calculate_resolution/2" do
    test "returns :one_second for time range up to 1 minute, Last 1 minute included" do
      now = DateTime.utc_now()

      for seconds <- [30, 60] do
        from = DateTime.add(now, -seconds, :second)
        assert Timeline.calculate_resolution(from, now) == :one_second
      end
    end

    test "returns :seconds for time range over 1 and up to 10 minutes, Last 10 minutes included" do
      now = DateTime.utc_now()

      for minutes <- [3, 10] do
        from = DateTime.add(now, -minutes, :minute)
        assert Timeline.calculate_resolution(from, now) == :seconds
      end
    end

    test "returns :minutes for time range 10 min - 2 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -30, :minute)

      assert Timeline.calculate_resolution(from, now) == :minutes
    end

    test "returns :minutes for time range just under 2 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -119, :minute)

      assert Timeline.calculate_resolution(from, now) == :minutes
    end

    test "returns :ten_minutes for time range 2 - 12 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -6, :hour)

      assert Timeline.calculate_resolution(from, now) == :ten_minutes
    end

    test "returns :hours for time range 12 - 48 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -24, :hour)

      assert Timeline.calculate_resolution(from, now) == :hours
    end

    test "returns :four_hours for time range 2 - 14 days" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -7, :day)

      assert Timeline.calculate_resolution(from, now) == :four_hours
    end

    test "returns :days for time range > 14 days" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -30, :day)

      assert Timeline.calculate_resolution(from, now) == :days
    end
  end

  describe "load_timeline_batch/2" do
    setup do
      {:ok, tenant} =
        AlterneraProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Batch Test Tenant"})
        |> Ash.create(authorize?: false)

      %{tenant: tenant}
    end

    test "returns buckets with continuation token when more data available", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -10, :minute)

      # Create enough data to require multiple batches
      for i <- 1..60 do
        create_test_exchange(tenant, DateTime.add(now, -i * 10, :second))
      end

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :seconds,
        filters: nil
      }

      assert {:ok, buckets, continuation} = Timeline.load_timeline_batch(request, nil)
      assert buckets != []
      # With 60 exchanges over a 600-bucket range at :seconds resolution, each batch
      # queries exactly one bucket — there are always more buckets remaining.
      assert continuation != nil
    end

    test "returns nil continuation when no more data", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -5, :minute)

      # Create just a few exchanges
      create_test_exchange(tenant, DateTime.add(now, -1, :minute))

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :minutes,
        filters: nil
      }

      # A 5-minute range at :minutes resolution produces exactly 5 buckets.
      # Exhaust them and assert we got nil continuation.
      {_buckets, final_continuation} = exhaust_batches(request)

      assert final_continuation == nil
    end

    test "returns {:ok, [], nil} when from is beyond all buckets", %{tenant: tenant} do
      # When from is far ahead of to (degenerate inverted range), every bucket's
      # bucket_end is <= from, so no buckets overlap and the result is immediately empty.
      now = DateTime.utc_now()
      far_future = DateTime.add(now, 2, :hour)

      request = %{
        tenant_id: tenant.id,
        from: far_future,
        to: now,
        resolution: :hours,
        filters: nil
      }

      assert {:ok, [], nil} = Timeline.load_timeline_batch(request, nil)
    end

    test "partial first bucket: from not aligned to boundary counts correctly", %{tenant: tenant} do
      # Bucket boundary is on the hour. Set from = 30 minutes past the hour so the
      # first bucket [hour, hour+1h) only partially overlaps.
      now = ~U[2024-01-15 10:00:00Z]
      from = ~U[2024-01-15 09:30:00Z]

      # Exchange inside the partial bucket window (09:30–10:00)
      inside = create_test_exchange(tenant, ~U[2024-01-15 09:45:00Z])
      # Exchange outside the window (before from)
      _outside = create_test_exchange(tenant, ~U[2024-01-15 09:15:00Z])

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :hours,
        filters: nil
      }

      # Exhaust all buckets for the 30-minute range
      {all_buckets, _} = exhaust_batches(request)

      total_count = Enum.sum(Enum.map(all_buckets, & &1.count))
      # Only the inside exchange should be counted; outside is before from
      assert total_count == 1
      _ = inside
    end
  end

  describe "load_one_bucket/3" do
    setup do
      {:ok, tenant} =
        AlterneraProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "load_one_bucket Test Tenant"})
        |> Ash.create(authorize?: false)

      %{tenant: tenant}
    end

    test "calls bucket_query_fn with base_query, bucket_start, bucket_end", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -2, :hour)

      create_test_exchange(tenant, DateTime.add(now, -1, :hour))

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :hours,
        filters: nil
      }

      # Custom query function: return count plus the window timestamps for assertion
      result =
        Timeline.load_one_bucket(request, nil, fn base_query, bucket_start, bucket_end ->
          import Ecto.Query

          query =
            base_query
            |> exclude(:select)
            |> exclude(:order_by)
            |> exclude(:limit)
            |> exclude(:offset)
            |> where([e], e.requested_at >= ^bucket_start and e.requested_at < ^bucket_end)
            |> select([e], count(e.id))

          count = AlterneraProxy.Repo.one(query)
          %{bucket_start: bucket_start, bucket_end: bucket_end, count: count}
        end)

      assert {:ok, [bucket], _continuation} = result
      assert is_struct(bucket.bucket_start, DateTime)
      assert is_struct(bucket.bucket_end, DateTime)
      assert bucket.count >= 0
    end

    test "returns {:ok, [], nil} without calling query_fn when from is beyond all buckets", %{
      tenant: tenant
    } do
      now = DateTime.utc_now()
      far_future = DateTime.add(now, 2, :hour)

      request = %{
        tenant_id: tenant.id,
        from: far_future,
        to: now,
        resolution: :hours,
        filters: nil
      }

      query_fn = fn _base_query, _bucket_start, _bucket_end ->
        flunk("query_fn should not be called when bucket is out of range")
      end

      assert {:ok, [], nil} = Timeline.load_one_bucket(request, nil, query_fn)
    end

    test "propagates errors from the query function", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :hours,
        filters: nil
      }

      query_fn = fn _base_query, _bucket_start, _bucket_end ->
        raise "simulated query error"
      end

      assert {:error, "Query failed: simulated query error"} =
               Timeline.load_one_bucket(request, nil, query_fn)
    end
  end

  defp exhaust_batches(request, continuation \\ nil, acc \\ []) do
    case Timeline.load_timeline_batch(request, continuation) do
      {:ok, buckets, nil} -> {Enum.reverse(buckets ++ acc), nil}
      {:ok, buckets, next} -> exhaust_batches(request, next, buckets ++ acc)
    end
  end

  # Helper function to create test exchanges
  defp create_test_exchange(tenant, requested_at, attrs \\ %{}) do
    id = AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(requested_at)

    base_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/test",
      status_code: Map.get(attrs, :status_code, 200),
      requested_at: requested_at,
      responded_at: DateTime.add(requested_at, 100, :millisecond),
      response_time_us: 100,
      client_ip: "127.0.0.1"
    }

    {:ok, exchange} =
      HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(base_attrs, attrs))
      |> Ash.Changeset.force_change_attribute(:id, id)
      |> Ash.create(authorize?: false, tenant: tenant.id)

    exchange
  end
end
