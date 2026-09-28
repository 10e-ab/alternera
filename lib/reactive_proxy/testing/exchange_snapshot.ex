defmodule ReactiveProxy.Testing.ExchangeSnapshot do
  @moduledoc """
  Builds snapshots of HTTP exchange data for test autocomplete.

  Snapshots capture the essential data needed for test editor autocomplete:
  - Request/response headers
  - Request/response bodies (truncated to 64KB)
  - Query parameters
  - Status code and timing

  Snapshots are stored on Test records and survive exchange deletion.
  """

  alias ReactiveProxy.Proxy.HttpExchange

  # 64KB
  @max_body_size 64 * 1024

  @doc """
  Builds a snapshot map from an HTTP exchange.

  Bodies larger than 64KB are truncated with "[truncated]" suffix.
  All timestamps are converted to ISO8601 strings.

  ## Examples

      iex> ExchangeSnapshot.build_snapshot(exchange)
      %{
        "method" => "POST",
        "url" => "https://api.example.com/users",
        "request_headers" => %{"content-type" => "application/json"},
        ...
      }
  """
  @spec build_snapshot(HttpExchange.t() | map()) :: map()
  def build_snapshot(%HttpExchange{} = exchange) do
    build_snapshot_from(exchange)
  end

  # In-memory exchange view (same shape as the Ash row, built by
  # `HttpExchangeRecorder.build_and_record_async/4`) — handed in by
  # the streaming auto-mock path so we can avoid a DB roundtrip.
  def build_snapshot(exchange) when is_map(exchange) do
    build_snapshot_from(exchange)
  end

  defp build_snapshot_from(exchange) do
    %{
      "method" => fetch(exchange, :method),
      "url" => fetch(exchange, :url),
      "request_headers" => fetch(exchange, :request_headers) || %{},
      "response_headers" => fetch(exchange, :response_headers) || %{},
      "query_params" => fetch(exchange, :query_params) || %{},
      "request_text_body" => truncate_body(fetch(exchange, :request_text_body)),
      "response_text_body" => truncate_body(fetch(exchange, :response_text_body)),
      "status_code" => fetch(exchange, :status_code),
      "response_time_us" => fetch(exchange, :response_time_us),
      "client_ip" => fetch(exchange, :client_ip),
      "proxy_user_id" => fetch(exchange, :proxy_user_id),
      "requested_at" => format_datetime(fetch(exchange, :requested_at))
    }
  end

  defp fetch(%HttpExchange{} = exchange, key), do: Map.get(exchange, key)
  defp fetch(exchange, key) when is_map(exchange), do: Map.get(exchange, key)

  @doc """
  Converts a snapshot map back to the format expected by the test editor.

  This is used when the original exchange has been deleted but the
  snapshot is available.
  """
  @spec to_exchange_data(map()) :: map()
  def to_exchange_data(snapshot) when is_map(snapshot) do
    %{
      method: snapshot["method"],
      url: snapshot["url"],
      request_headers: snapshot["request_headers"] || %{},
      response_headers: snapshot["response_headers"] || %{},
      query_params: snapshot["query_params"] || %{},
      request_text_body: snapshot["request_text_body"],
      response_text_body: snapshot["response_text_body"],
      status_code: snapshot["status_code"],
      response_time_us: snapshot["response_time_us"],
      client_ip: snapshot["client_ip"],
      proxy_user_id: snapshot["proxy_user_id"],
      requested_at: parse_datetime(snapshot["requested_at"])
    }
  end

  def to_exchange_data(nil), do: empty_exchange_data()
  def to_exchange_data(_), do: empty_exchange_data()

  @doc """
  Returns an empty exchange data structure.
  """
  @spec empty_exchange_data() :: map()
  def empty_exchange_data do
    %{
      method: nil,
      url: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_text_body: nil,
      response_text_body: nil,
      status_code: nil,
      response_time_us: nil,
      client_ip: nil,
      proxy_user_id: nil,
      requested_at: nil
    }
  end

  # Private helpers

  defp truncate_body(nil), do: nil

  defp truncate_body(body) when is_binary(body) do
    if byte_size(body) > @max_body_size do
      truncated = binary_part(body, 0, @max_body_size)
      truncated <> "[truncated]"
    else
      body
    end
  end

  defp format_datetime(nil), do: nil

  defp format_datetime(%DateTime{} = dt) do
    DateTime.to_iso8601(dt)
  end

  defp format_datetime(%NaiveDateTime{} = ndt) do
    ndt
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  defp parse_datetime(nil), do: nil

  defp parse_datetime(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_datetime(_), do: nil
end
