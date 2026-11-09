defmodule AlterneraProxy.Search.TimelineSatellitesTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Search.{TimelineBodySize, TimelineResponseTime, TimelineStatusCodes}

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{name: "Satellite Test Tenant"})
      |> Ash.create(authorize?: false)

    %{tenant: tenant}
  end

  # ──────────────────────────────────────────────────────────────────────────
  # TimelineStatusCodes
  # ──────────────────────────────────────────────────────────────────────────

  describe "TimelineStatusCodes.load_timeline_batch/2" do
    test "counts exchanges by status class correctly", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      create_exchange(tenant, DateTime.add(now, -50, :minute), status_code: 200)
      create_exchange(tenant, DateTime.add(now, -40, :minute), status_code: 301)
      create_exchange(tenant, DateTime.add(now, -30, :minute), status_code: 404)
      create_exchange(tenant, DateTime.add(now, -20, :minute), status_code: 503)
      # Non-standard code ≥ 600: counted in both total and status_5xx (no upper bound)
      create_exchange(tenant, DateTime.add(now, -10, :minute), status_code: 600)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineStatusCodes.load_timeline_batch/2)

      total = Enum.sum(Enum.map(buckets, & &1.count))
      s2xx = Enum.sum(Enum.map(buckets, & &1.status_2xx))
      s3xx = Enum.sum(Enum.map(buckets, & &1.status_3xx))
      s4xx = Enum.sum(Enum.map(buckets, & &1.status_4xx))
      s5xx = Enum.sum(Enum.map(buckets, & &1.status_5xx))

      assert total == 5
      assert s2xx == 1
      assert s3xx == 1
      assert s4xx == 1
      # status_5xx has no upper bound, so non-standard codes ≥ 600 are included
      assert s5xx == 2
    end

    test "returns zero counts for an empty time range", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineStatusCodes.load_timeline_batch/2)

      assert Enum.sum(Enum.map(buckets, & &1.count)) == 0
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # TimelineResponseTime
  # ──────────────────────────────────────────────────────────────────────────

  describe "TimelineResponseTime.load_timeline_batch/2" do
    test "returns avg, p95, and max response times", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      create_exchange(tenant, DateTime.add(now, -50, :minute), response_time_us: 100)
      create_exchange(tenant, DateTime.add(now, -40, :minute), response_time_us: 200)
      create_exchange(tenant, DateTime.add(now, -30, :minute), response_time_us: 900)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineResponseTime.load_timeline_batch/2)

      total = Enum.sum(Enum.map(buckets, & &1.count))
      max = buckets |> Enum.map(& &1.max_response_time) |> Enum.reject(&is_nil/1) |> Enum.max()

      # Weighted average across buckets: sum(avg * count) / sum(count)
      # Needed because exchanges may fall in different hour-aligned buckets
      avg =
        buckets
        |> Enum.filter(& &1.avg_response_time)
        |> Enum.reduce({0.0, 0}, fn b, {ws, cs} ->
          {ws + b.avg_response_time * b.count, cs + b.count}
        end)
        |> then(fn {ws, cs} -> if cs > 0, do: ws / cs, else: 0.0 end)

      assert total == 3
      # avg(100, 200, 900) = 400 across the whole range
      assert_in_delta avg, 400.0, 10.0
      assert_in_delta max, 900.0, 1.0
    end

    test "excludes nil response_time_us from aggregates", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      # Exchange with no response time (e.g. connection reset before response)
      create_exchange(tenant, DateTime.add(now, -50, :minute), response_time_us: nil)
      create_exchange(tenant, DateTime.add(now, -40, :minute), response_time_us: 500)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineResponseTime.load_timeline_batch/2)

      total = Enum.sum(Enum.map(buckets, & &1.count))
      avg = buckets |> Enum.map(& &1.avg_response_time) |> Enum.reject(&is_nil/1) |> Enum.sum()

      assert total == 2
      assert_in_delta avg, 500.0, 10.0
    end

    test "an empty bucket has no times rather than zero", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineResponseTime.load_timeline_batch/2)

      assert Enum.sum(Enum.map(buckets, & &1.count)) == 0
      assert Enum.all?(buckets, &(&1.avg_response_time == nil and &1.max_response_time == nil))
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # TimelineBodySize
  # ──────────────────────────────────────────────────────────────────────────

  describe "TimelineBodySize.load_timeline_batch/2" do
    test "returns avg and max body sizes", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      create_exchange(tenant, DateTime.add(now, -50, :minute),
        request_body_size: 100,
        response_body_size: 500
      )

      create_exchange(tenant, DateTime.add(now, -40, :minute),
        request_body_size: 300,
        response_body_size: 1500
      )

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBodySize.load_timeline_batch/2)

      total = Enum.sum(Enum.map(buckets, & &1.count))
      max_resp = Enum.max(Enum.map(buckets, fn b -> b.max_response_size || 0 end))

      # Weighted average across buckets: needed when exchanges fall in different
      # hour-aligned buckets depending on when the test runs
      avg_req =
        buckets
        |> Enum.reduce({0.0, 0}, fn b, {ws, cs} ->
          {ws + b.avg_request_size * b.count, cs + b.count}
        end)
        |> then(fn {ws, cs} -> if cs > 0, do: ws / cs, else: 0.0 end)

      assert total == 2
      assert_in_delta avg_req, 200.0, 10.0
      assert_in_delta max_resp, 1500.0, 1.0
    end

    test "returns zero sizes for empty bucket", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBodySize.load_timeline_batch/2)

      assert Enum.sum(Enum.map(buckets, & &1.count)) == 0
      assert Enum.all?(buckets, &(&1.avg_request_size == 0.0))
      assert Enum.all?(buckets, &(&1.max_request_size == 0))
    end

    test "treats nil body sizes as 0 via coalesce", %{tenant: tenant} do
      now = DateTime.utc_now()
      from = DateTime.add(now, -1, :hour)

      create_exchange(tenant, DateTime.add(now, -50, :minute),
        request_body_size: nil,
        response_body_size: nil
      )

      request = build_request(tenant, from, now, :hours)

      {buckets, _} = exhaust_batches(request, &TimelineBodySize.load_timeline_batch/2)

      total = Enum.sum(Enum.map(buckets, & &1.count))
      avg_req = Enum.sum(Enum.map(buckets, & &1.avg_request_size))

      assert total == 1
      assert avg_req == 0.0
    end
  end

  # ──────────────────────────────────────────────────────────────────────────
  # Helpers
  # ──────────────────────────────────────────────────────────────────────────

  defp build_request(tenant, from, to, resolution) do
    %{
      tenant_id: tenant.id,
      from: from,
      to: to,
      resolution: resolution,
      filters: nil
    }
  end

  # Exhaust all batches for a request, returning {all_buckets, nil}.
  defp exhaust_batches(request, load_fn, continuation \\ nil, acc \\ []) do
    case load_fn.(request, continuation) do
      {:ok, buckets, nil} -> {Enum.reverse(buckets ++ acc), nil}
      {:ok, buckets, next} -> exhaust_batches(request, load_fn, next, buckets ++ acc)
    end
  end

  defp create_exchange(tenant, requested_at, attrs) do
    id = AlterneraProxy.UUIDv7TestHelper.uuid7_from_datetime(requested_at)

    base = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com/test",
      status_code: Keyword.get(attrs, :status_code, 200),
      requested_at: requested_at,
      responded_at: DateTime.add(requested_at, 100, :millisecond),
      response_time_us: Keyword.get(attrs, :response_time_us, 100),
      request_body_size: Keyword.get(attrs, :request_body_size, 0),
      response_body_size: Keyword.get(attrs, :response_body_size, 0),
      client_ip: "127.0.0.1"
    }

    {:ok, exchange} =
      HttpExchange
      |> Ash.Changeset.for_create(:create, base)
      |> Ash.Changeset.force_change_attribute(:id, id)
      |> Ash.create(authorize?: false, tenant: tenant.id)

    exchange
  end
end
