defmodule ReactiveProxy.Proxy.ProtocolDetector do
  @moduledoc """
  Detects client's desired protocol from request headers.
  Supports HTTP/2 upgrade detection and protocol preference hints.
  """

  @doc """
  Detects the client's preferred protocol from request headers.

  Returns:
  - `:http2` if client wants HTTP/2 (via Upgrade header)
  - `:http1` if client explicitly wants HTTP/1.1
  - `:auto` if no preference specified (let proxy decide)
  """
  def detect_client_preference(headers) when is_list(headers) do
    headers_map = headers_to_map(headers)

    cond do
      # Check for h2c upgrade request
      has_h2c_upgrade?(headers_map) ->
        :http2

      # Check for custom preference header (optional extension)
      has_protocol_preference?(headers_map) ->
        parse_preference_header(headers_map)

      # Check if client explicitly doesn't want HTTP/2
      has_http1_only?(headers_map) ->
        :http1

      # No preference specified
      true ->
        :auto
    end
  end

  def detect_client_preference(headers) when is_map(headers) do
    headers
    |> Map.to_list()
    |> detect_client_preference()
  end

  @doc """
  Checks if request has h2c upgrade headers.
  """
  def has_h2c_upgrade?(headers) when is_map(headers) do
    upgrade = Map.get(headers, "upgrade", "")
    connection = Map.get(headers, "connection", "")

    String.downcase(upgrade) == "h2c" &&
      String.contains?(String.downcase(connection), "upgrade")
  end

  def has_h2c_upgrade?(headers) when is_list(headers) do
    headers
    |> headers_to_map()
    |> has_h2c_upgrade?()
  end

  @doc """
  Extracts HTTP2-Settings header if present.
  """
  def get_http2_settings(headers) when is_map(headers) do
    Map.get(headers, "http2-settings")
  end

  def get_http2_settings(headers) when is_list(headers) do
    headers
    |> headers_to_map()
    |> get_http2_settings()
  end

  @doc """
  Checks if headers should be forwarded for protocol upgrade.
  """
  def should_forward_upgrade?(headers) do
    has_h2c_upgrade?(headers)
  end

  @doc """
  Filters headers to include only those needed for protocol upgrade.
  """
  def filter_upgrade_headers(headers) when is_list(headers) do
    headers_map = headers_to_map(headers)

    if has_h2c_upgrade?(headers_map) do
      # Include upgrade-related headers
      Enum.filter(headers, fn {key, _value} ->
        lower_key = String.downcase(key)
        lower_key in ["upgrade", "connection", "http2-settings"]
      end)
    else
      []
    end
  end

  # Private functions

  defp headers_to_map(headers) do
    Enum.reduce(headers, %{}, fn {key, value}, acc ->
      Map.put(acc, String.downcase(key), value)
    end)
  end

  defp has_protocol_preference?(headers_map) do
    Map.has_key?(headers_map, "x-upstream-protocol")
  end

  defp parse_preference_header(headers_map) do
    case Map.get(headers_map, "x-upstream-protocol", "") |> String.downcase() do
      "http2" -> :http2
      "h2" -> :http2
      "http/2" -> :http2
      "http1.1" -> :http1
      "http/1.1" -> :http1
      "http1" -> :http1
      _ -> :auto
    end
  end

  defp has_http1_only?(headers_map) do
    # Check if client explicitly wants HTTP/1.1 only
    case Map.get(headers_map, "connection", "") |> String.downcase() do
      # Connection: close doesn't mean HTTP/1.1 only
      "close" -> false
      _ -> false
    end
  end
end
