defmodule ReactiveProxy.Search.Timeline do
  @moduledoc """
  Timeline data aggregation for search visualization.

  Aggregates HTTP exchanges into time buckets for timeline display.
  Supports dynamic resolution based on time range and progressive loading.
  """

  import Ecto.Query
  require Logger

  alias ReactiveProxy.Repo

  # Query timeout in milliseconds (15 seconds)
  @query_timeout 15_000
  # Warning threshold for slow queries (500ms)
  @slow_query_threshold_ms 500

  @type resolution ::
          :one_second | :seconds | :minutes | :quarter_hours | :hours | :four_hours | :days

  @type timeline_bucket :: %{
          bucket_start: DateTime.t(),
          count: non_neg_integer()
        }

  @type timeline_request :: %{
          tenant_id: Ecto.UUID.t(),
          from: DateTime.t(),
          to: DateTime.t(),
          resolution: resolution() | nil,
          filters: map() | nil,
          base_query: Ecto.Query.t() | nil,
          offset: non_neg_integer(),
          limit: pos_integer()
        }

  @type timeline_response :: %{
          buckets: [timeline_bucket()],
          resolution: resolution(),
          total_count: non_neg_integer(),
          has_more: boolean(),
          bucket_duration_seconds: pos_integer()
        }

  @default_limit 50

  @doc """
  Returns the bucket duration in seconds for a given resolution.
  """
  @spec bucket_duration_seconds(resolution()) :: pos_integer()
  def bucket_duration_seconds(:one_second), do: 1
  def bucket_duration_seconds(:seconds), do: 10
  def bucket_duration_seconds(:minutes), do: 60
  def bucket_duration_seconds(:quarter_hours), do: 900
  def bucket_duration_seconds(:hours), do: 3600
  def bucket_duration_seconds(:four_hours), do: 14400
  def bucket_duration_seconds(:days), do: 86400

  @doc """
  Calculates the appropriate resolution based on time range.

  Returns a resolution that aims for 60-120 data points.

  Resolution thresholds:
  - < 1 minute: 1-second buckets
  - 1 - 5 minutes: 10-second buckets
  - 5 min - 2 hours: 1-minute buckets
  - 2 - 12 hours: 15-minute buckets
  - 12 - 48 hours: 1-hour buckets
  - 2 - 14 days: 4-hour buckets
  - > 14 days: 1-day buckets
  """
  @spec calculate_resolution(DateTime.t(), DateTime.t()) :: resolution()
  def calculate_resolution(from, to) do
    # Calculate range in seconds
    range_seconds = DateTime.diff(to, from, :second)

    cond do
      # < 1 minute (60 seconds) -> 1-second buckets
      range_seconds < 60 -> :one_second
      # 1 - 5 minutes (300 seconds) -> 10-second buckets
      range_seconds < 300 -> :seconds
      # 5 min - 2 hours (7200 seconds) -> 1-minute buckets
      range_seconds < 7200 -> :minutes
      # 2 - 12 hours (43200 seconds) -> 15-minute buckets
      range_seconds < 43200 -> :quarter_hours
      # 12 - 48 hours (172800 seconds) -> 1-hour buckets
      range_seconds < 172_800 -> :hours
      # 2 - 14 days (1209600 seconds) -> 4-hour buckets
      range_seconds < 1_209_600 -> :four_hours
      # > 14 days -> 1-day buckets
      true -> :days
    end
  end

  @doc """
  Gets timeline data for the given request parameters.

  Returns aggregated buckets ordered by time descending (newest first).
  """
  @spec get_timeline_data(timeline_request()) :: {:ok, timeline_response()} | {:error, term()}
  def get_timeline_data(request) do
    resolution = request.resolution || calculate_resolution(request.from, request.to)
    limit = request.limit || @default_limit
    offset = request.offset || 0

    try do
      # Get total count first (for all matching exchanges)
      total_count = get_total_count(request)

      # Get aggregated buckets
      buckets = query_timeline_buckets(request, resolution, limit, offset)

      # Check if there are more buckets
      all_bucket_count = count_total_buckets(request, resolution)
      has_more = offset + length(buckets) < all_bucket_count

      {:ok,
       %{
         buckets: buckets,
         resolution: resolution,
         total_count: total_count,
         has_more: has_more,
         bucket_duration_seconds: bucket_duration_seconds(resolution)
       }}
    rescue
      e ->
        Logger.error("Failed to get timeline data: #{inspect(e)}")
        {:error, "Query failed: #{Exception.message(e)}"}
    end
  end

  @doc """
  Loads a batch of timeline buckets for progressive loading.

  Returns the batch and a continuation token for the next batch.
  """
  @spec load_timeline_batch(timeline_request(), term() | nil) ::
          {:ok, [timeline_bucket()], term() | nil} | {:error, term()}
  def load_timeline_batch(request, continuation \\ nil) do
    resolution = request.resolution || calculate_resolution(request.from, request.to)
    limit = request.limit || @default_limit

    # Continuation is the offset for the next batch
    offset = continuation || 0

    try do
      buckets = query_timeline_buckets(request, resolution, limit, offset)

      # Calculate next continuation
      next_offset = offset + length(buckets)
      all_bucket_count = count_total_buckets(request, resolution)

      next_continuation =
        if next_offset < all_bucket_count do
          next_offset
        else
          nil
        end

      {:ok, buckets, next_continuation}
    rescue
      e ->
        Logger.error("Failed to load timeline batch: #{inspect(e)}")
        {:error, "Query failed: #{Exception.message(e)}"}
    end
  end

  @doc """
  Returns the PostgreSQL date_trunc interval for a resolution.
  """
  @spec resolution_to_trunc_interval(resolution()) :: String.t()
  def resolution_to_trunc_interval(:one_second), do: "second"
  def resolution_to_trunc_interval(:seconds), do: "second"
  def resolution_to_trunc_interval(:minutes), do: "minute"
  def resolution_to_trunc_interval(:quarter_hours), do: "minute"
  def resolution_to_trunc_interval(:hours), do: "hour"
  def resolution_to_trunc_interval(:four_hours), do: "hour"
  def resolution_to_trunc_interval(:days), do: "day"

  # Private functions

  defp get_total_count(request) do
    base_query = build_base_query(request)

    query =
      base_query
      |> select([e], count(e.id))

    {time_us, result} =
      :timer.tc(fn ->
        Repo.one(query, timeout: @query_timeout)
      end)

    time_ms = div(time_us, 1000)

    if time_ms > @slow_query_threshold_ms do
      Logger.warning("[Timeline] Slow total count query: #{time_ms}ms")
    end

    result
  end

  defp count_total_buckets(request, resolution) do
    # Use the pre-filtered base_query if available, otherwise build from filters
    base_query = build_base_query(request)

    # Remove the select clause from base_query before adding count
    base_query = exclude(base_query, :select)

    # Count distinct buckets based on resolution - use count(DISTINCT bucket_expr)
    query =
      case resolution do
        r when r in [:seconds, :quarter_hours, :four_hours] ->
          bucket_seconds = bucket_duration_seconds(resolution)

          base_query
          |> select(
            [e],
            count(
              fragment(
                "to_timestamp(floor(extract(epoch from ?) / ?) * ?)",
                e.requested_at,
                ^bucket_seconds,
                ^bucket_seconds
              ),
              :distinct
            )
          )

        _ ->
          interval = resolution_to_trunc_interval(resolution)

          base_query
          |> select(
            [e],
            count(fragment("date_trunc(?, ?)", ^interval, e.requested_at), :distinct)
          )
      end

    {time_us, result} =
      :timer.tc(fn ->
        Repo.one(query, timeout: @query_timeout)
      end)

    time_ms = div(time_us, 1000)

    if time_ms > @slow_query_threshold_ms do
      Logger.warning("[Timeline] Slow bucket count query: #{time_ms}ms")
    end

    result || 0
  end

  defp query_timeline_buckets(request, resolution, limit, offset) do
    # Use the pre-filtered base_query if available, otherwise build from filters
    base_query = build_base_query(request)

    # Select only id and requested_at columns needed for aggregation
    filtered_query =
      base_query
      |> exclude(:select)
      |> select([e], %{id: e.id, requested_at: e.requested_at})

    # Build aggregation query based on resolution using subquery
    query =
      case resolution do
        r when r in [:seconds, :quarter_hours, :four_hours] ->
          bucket_seconds = bucket_duration_seconds(resolution)

          from(e in subquery(filtered_query),
            select: %{
              bucket_start:
                fragment(
                  "to_timestamp(floor(extract(epoch from ?) / ?) * ?)",
                  e.requested_at,
                  ^bucket_seconds,
                  ^bucket_seconds
                ),
              count: count(e.id)
            },
            group_by: 1,
            order_by: [desc: 1],
            limit: ^limit,
            offset: ^offset
          )

        _ ->
          interval = resolution_to_trunc_interval(resolution)

          from(e in subquery(filtered_query),
            select: %{
              bucket_start: fragment("date_trunc(?, ?)", ^interval, e.requested_at),
              count: count(e.id)
            },
            group_by: 1,
            order_by: [desc: 1],
            limit: ^limit,
            offset: ^offset
          )
      end

    {time_us, query_result} =
      :timer.tc(fn ->
        Repo.all(query, timeout: @query_timeout)
      end)

    time_ms = div(time_us, 1000)

    if time_ms > @slow_query_threshold_ms do
      Logger.warning(
        "[Timeline] Slow buckets query: #{time_ms}ms (limit=#{limit}, offset=#{offset})"
      )
    end

    case query_result do
      results when is_list(results) ->
        Enum.map(results, fn result ->
          %{
            bucket_start: normalize_timestamp(result.bucket_start),
            count: result.count
          }
        end)

      {:error, error} ->
        Logger.error("[Timeline] Query failed: #{inspect(error)}")
        []
    end
  end

  # Convert NaiveDateTime from PostgreSQL to DateTime with UTC timezone
  defp normalize_timestamp(%NaiveDateTime{} = ndt) do
    DateTime.from_naive!(ndt, "Etc/UTC")
  end

  defp normalize_timestamp(%DateTime{} = dt), do: dt
  defp normalize_timestamp(other), do: other

  defp build_filter_sql(nil, start_idx), do: {"", [], start_idx}
  defp build_filter_sql(filters, start_idx) when map_size(filters) == 0, do: {"", [], start_idx}

  defp build_filter_sql(filters, start_idx) do
    conditions = Map.get(filters, "conditions", [])

    {sql_parts, params, next_idx} =
      Enum.reduce(conditions, {[], [], start_idx}, fn condition, {sqls, params, idx} ->
        case build_condition_sql(condition, idx) do
          {nil, _, _} -> {sqls, params, idx}
          {sql, param, new_idx} -> {[sql | sqls], [param | params], new_idx}
        end
      end)

    sql = Enum.reverse(sql_parts) |> Enum.join(" ")
    params = Enum.reverse(params)
    {sql, params, next_idx}
  end

  defp build_condition_sql(%{"field" => "status_code", "operator" => op, "value" => value}, idx) do
    status = parse_integer(value)

    case op do
      "eq" -> {"AND status_code = $#{idx}", status, idx + 1}
      "gte" -> {"AND status_code >= $#{idx}", status, idx + 1}
      "lte" -> {"AND status_code <= $#{idx}", status, idx + 1}
      "gt" -> {"AND status_code > $#{idx}", status, idx + 1}
      "lt" -> {"AND status_code < $#{idx}", status, idx + 1}
      _ -> {nil, nil, idx}
    end
  end

  defp build_condition_sql(%{"field" => "method", "operator" => "eq", "value" => value}, idx) do
    {"AND method = $#{idx}", value, idx + 1}
  end

  defp build_condition_sql(%{"field" => "url", "operator" => "contains", "value" => value}, idx) do
    {"AND url LIKE $#{idx}", "%#{value}%", idx + 1}
  end

  defp build_condition_sql(_, idx), do: {nil, nil, idx}

  defp build_base_query(request) do
    # If a pre-filtered query is provided, use it (this ensures timeline matches search results)
    if request[:base_query] do
      request.base_query
    else
      # Fallback to building query from filters (for backward compatibility)
      # Convert tenant_id to raw binary UUID if it's a string
      tenant_id_binary = ensure_uuid_binary(request.tenant_id)

      # Start with base query for http_exchanges table
      query =
        from(e in "http_exchanges",
          where: e.tenant_id == ^tenant_id_binary,
          where: e.requested_at >= ^request.from,
          where: e.requested_at <= ^request.to
        )

      # Apply additional filters if present
      apply_filters(query, request.filters)
    end
  end

  defp ensure_uuid_binary(uuid) when is_binary(uuid) do
    case Ecto.UUID.dump(uuid) do
      {:ok, binary} -> binary
      :error -> uuid
    end
  end

  defp ensure_uuid_binary(uuid), do: uuid

  defp apply_filters(query, nil), do: query
  defp apply_filters(query, filters) when map_size(filters) == 0, do: query

  defp apply_filters(query, filters) do
    conditions = Map.get(filters, "conditions", [])

    Enum.reduce(conditions, query, fn condition, acc_query ->
      apply_filter_condition(acc_query, condition)
    end)
  end

  defp apply_filter_condition(query, %{
         "field" => "status_code",
         "operator" => op,
         "value" => value
       }) do
    status = parse_integer(value)

    case op do
      "eq" -> where(query, [e], e.status_code == ^status)
      "gte" -> where(query, [e], e.status_code >= ^status)
      "lte" -> where(query, [e], e.status_code <= ^status)
      "gt" -> where(query, [e], e.status_code > ^status)
      "lt" -> where(query, [e], e.status_code < ^status)
      _ -> query
    end
  end

  defp apply_filter_condition(query, %{"field" => "method", "operator" => "eq", "value" => value}) do
    where(query, [e], e.method == ^value)
  end

  defp apply_filter_condition(query, %{
         "field" => "url",
         "operator" => "contains",
         "value" => value
       }) do
    pattern = "%#{value}%"
    where(query, [e], like(e.url, ^pattern))
  end

  defp apply_filter_condition(query, _), do: query

  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(value) when is_binary(value), do: String.to_integer(value)
end
