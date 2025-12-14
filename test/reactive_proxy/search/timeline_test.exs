defmodule ReactiveProxy.Search.TimelineTest do
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Search.Timeline
  alias ReactiveProxy.Proxy.HttpExchange

  describe "bucket_duration_seconds/1" do
    test "returns correct duration for each resolution" do
      assert Timeline.bucket_duration_seconds(:one_second) == 1
      assert Timeline.bucket_duration_seconds(:seconds) == 10
      assert Timeline.bucket_duration_seconds(:minutes) == 60
      assert Timeline.bucket_duration_seconds(:quarter_hours) == 900
      assert Timeline.bucket_duration_seconds(:hours) == 3600
      assert Timeline.bucket_duration_seconds(:four_hours) == 14400
      assert Timeline.bucket_duration_seconds(:days) == 86400
    end
  end

  describe "calculate_resolution/2" do
    test "returns :one_second for time range < 1 minute" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -30, :second)

      assert Timeline.calculate_resolution(from, now) == :one_second
    end

    test "returns :seconds for time range 1-5 minutes" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -3, :minute)

      assert Timeline.calculate_resolution(from, now) == :seconds
    end

    test "returns :minutes for time range 5 min - 2 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -30, :minute)

      assert Timeline.calculate_resolution(from, now) == :minutes
    end

    test "returns :minutes for time range just under 2 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -119, :minute)

      assert Timeline.calculate_resolution(from, now) == :minutes
    end

    test "returns :quarter_hours for time range 2 - 12 hours" do
      now = DateTime.utc_now()
      from = DateTime.add(now, -6, :hour)

      assert Timeline.calculate_resolution(from, now) == :quarter_hours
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

  describe "get_timeline_data/1" do
    setup do
      # Create a tenant for testing
      {:ok, tenant} =
        ReactiveProxy.Accounts.Tenant
        |> Ash.Changeset.for_create(:create, %{name: "Test Tenant"})
        |> Ash.create(authorize?: false)

      %{tenant: tenant}
    end

    test "returns empty buckets when no data exists", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -5, :minute)

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: nil,
        filters: nil,
        offset: 0,
        limit: 50
      }

      assert {:ok, response} = Timeline.get_timeline_data(request)
      assert response.buckets == []
      assert response.total_count == 0
      assert response.has_more == false
    end

    test "returns aggregated buckets ordered by time descending", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -5, :minute)

      # Create test exchanges at different times
      create_test_exchange(tenant, DateTime.add(now, -1, :minute))
      create_test_exchange(tenant, DateTime.add(now, -1, :minute))
      create_test_exchange(tenant, DateTime.add(now, -2, :minute))
      create_test_exchange(tenant, DateTime.add(now, -3, :minute))

      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :minutes,
        filters: nil,
        offset: 0,
        limit: 50
      }

      assert {:ok, response} = Timeline.get_timeline_data(request)
      assert length(response.buckets) > 0
      assert response.total_count == 4

      # Verify buckets are ordered newest first
      bucket_times = Enum.map(response.buckets, & &1.bucket_start)
      assert bucket_times == Enum.sort(bucket_times, {:desc, DateTime})
    end

    test "respects filters when aggregating", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -5, :minute)

      # Create exchanges with different status codes
      create_test_exchange(tenant, DateTime.add(now, -1, :minute), %{status_code: 200})
      create_test_exchange(tenant, DateTime.add(now, -1, :minute), %{status_code: 500})
      create_test_exchange(tenant, DateTime.add(now, -2, :minute), %{status_code: 500})

      # Filter for 500 errors only
      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :minutes,
        filters: %{
          "conditions" => [
            %{"field" => "status_code", "operator" => "gte", "value" => 500}
          ]
        },
        offset: 0,
        limit: 50
      }

      assert {:ok, response} = Timeline.get_timeline_data(request)
      assert response.total_count == 2
    end

    test "supports pagination with offset and limit", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -10, :minute)

      # Create exchanges spread across multiple minutes
      for i <- 1..5 do
        create_test_exchange(tenant, DateTime.add(now, -i, :minute))
      end

      # Get first page
      request = %{
        tenant_id: tenant.id,
        from: from,
        to: now,
        resolution: :minutes,
        filters: nil,
        offset: 0,
        limit: 2
      }

      assert {:ok, response1} = Timeline.get_timeline_data(request)
      assert length(response1.buckets) == 2
      assert response1.has_more == true

      # Get second page
      request2 = %{request | offset: 2}
      assert {:ok, response2} = Timeline.get_timeline_data(request2)
      assert length(response2.buckets) == 2

      # Verify no overlap between pages
      page1_times = Enum.map(response1.buckets, & &1.bucket_start)
      page2_times = Enum.map(response2.buckets, & &1.bucket_start)
      assert MapSet.disjoint?(MapSet.new(page1_times), MapSet.new(page2_times))
    end
  end

  describe "load_timeline_batch/2" do
    setup do
      {:ok, tenant} =
        ReactiveProxy.Accounts.Tenant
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
        filters: nil,
        offset: 0,
        limit: 20
      }

      assert {:ok, buckets, continuation} = Timeline.load_timeline_batch(request, nil)
      assert length(buckets) > 0
      # Should have continuation if more data
      assert continuation != nil || length(buckets) < 20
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
        filters: nil,
        offset: 0,
        limit: 50
      }

      assert {:ok, _buckets, continuation} = Timeline.load_timeline_batch(request, nil)
      assert continuation == nil
    end
  end

  # Helper function to create test exchanges
  defp create_test_exchange(tenant, requested_at, attrs \\ %{}) do
    base_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/test",
      status_code: Map.get(attrs, :status_code, 200),
      requested_at: requested_at,
      responded_at: DateTime.add(requested_at, 100, :millisecond),
      response_time_ms: 100,
      client_ip: "127.0.0.1"
    }

    {:ok, exchange} =
      HttpExchange
      |> Ash.Changeset.for_create(:create, Map.merge(base_attrs, attrs))
      |> Ash.create(authorize?: false, tenant: tenant.id)

    exchange
  end
end
