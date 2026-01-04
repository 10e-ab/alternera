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
  @spec build_snapshot(HttpExchange.t()) :: map()
  def build_snapshot(%HttpExchange{} = exchange) do
    %{
      "method" => exchange.method,
      "url" => exchange.url,
      "request_headers" => exchange.request_headers || %{},
      "response_headers" => exchange.response_headers || %{},
      "query_params" => exchange.query_params || %{},
      "request_text_body" => truncate_body(exchange.request_text_body),
      "response_text_body" => truncate_body(exchange.response_text_body),
      "status_code" => exchange.status_code,
      "response_time_ms" => exchange.response_time_ms,
      "client_ip" => exchange.client_ip,
      "requested_at" => format_datetime(exchange.requested_at)
    }
  end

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
      response_time_ms: snapshot["response_time_ms"],
      client_ip: snapshot["client_ip"],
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
      response_time_ms: nil,
      client_ip: nil,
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
