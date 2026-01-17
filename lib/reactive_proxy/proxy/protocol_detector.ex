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
  Handles both lowercase and original-case header keys.
  """
  def has_h2c_upgrade?(headers) when is_map(headers) do
    # Normalize to lowercase map for consistent lookup
    normalized = normalize_headers_map(headers)
    upgrade = Map.get(normalized, "upgrade", "")
    connection = Map.get(normalized, "connection", "")

    String.downcase(upgrade) == "h2c" &&
      String.contains?(String.downcase(connection), "upgrade")
  end

  def has_h2c_upgrade?(headers) when is_list(headers) do
    headers
    |> headers_to_map()
    |> has_h2c_upgrade?()
  end

  # Normalize map keys to lowercase for case-insensitive lookup
  defp normalize_headers_map(headers) when is_map(headers) do
    Enum.reduce(headers, %{}, fn {key, value}, acc ->
      Map.put(acc, String.downcase(to_string(key)), value)
    end)
  end

  @doc """
  Extracts HTTP2-Settings header if present.
  Handles both lowercase and original-case header keys.
  """
  def get_http2_settings(headers) when is_map(headers) do
    normalized = normalize_headers_map(headers)
    Map.get(normalized, "http2-settings")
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
end
