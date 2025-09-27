defmodule ReactiveProxy.Proxy.ProtocolUpgrader do
  @moduledoc """
  Handles protocol negotiation and upgrades for HTTP/2 connections.
  Supports ALPN negotiation, HTTP/2 upgrade headers, and h2c (cleartext HTTP/2).
  """

  require Logger

  @type protocol :: :http1 | :http2
  @type upgrade_method :: :alpn | :upgrade_header | :h2c | :prior_knowledge

  @doc """
  Determines the best protocol to use for a given connection.
  """
  def negotiate_protocol(url, opts \\ []) do
    uri = URI.parse(url)
    protocols = Keyword.get(opts, :protocols, [:http2, :http1])
    method = determine_upgrade_method(uri, opts)

    case method do
      :alpn ->
        negotiate_with_alpn(uri, protocols, opts)

      :h2c ->
        negotiate_h2c_upgrade(uri, opts)

      :prior_knowledge ->
        {:ok, :http2, %{method: :prior_knowledge}}

      :upgrade_header ->
        check_upgrade_capability(uri, opts)

      _ ->
        {:ok, :http1, %{method: :none}}
    end
  end

  @doc """
  Creates ALPN protocols list for TLS negotiation.
  """
  def alpn_protocols(protocols) do
    protocols
    |> Enum.map(&protocol_to_alpn/1)
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Checks if a host supports HTTP/2 based on cached information.
  """
  def supports_http2?(host) do
    case get_cached_protocol_info(host) do
      {:ok, info} -> info.supports_http2
      _ -> :unknown
    end
  end

  @doc """
  Updates cached protocol information for a host.
  """
  def update_host_protocol(host, protocol, supports_http2) do
    info = %{
      host: host,
      last_protocol: protocol,
      supports_http2: supports_http2,
      updated_at: DateTime.utc_now()
    }

    cache_protocol_info(host, info)
  end

  @doc """
  Handles HTTP/2 upgrade via Upgrade header (h2c).
  """
  def create_h2c_upgrade_headers() do
    [
      {"connection", "Upgrade, HTTP2-Settings"},
      {"upgrade", "h2c"},
      {"http2-settings", encode_http2_settings()}
    ]
  end

  @doc """
  Parses server's upgrade response headers.
  """
  def parse_upgrade_response(headers) do
    headers_map = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

    cond do
      headers_map["upgrade"] == "h2c" and
          String.contains?(headers_map["connection"] || "", "Upgrade") ->
        {:ok, :http2, :h2c}

      headers_map["alt-svc"] && String.contains?(headers_map["alt-svc"], "h2") ->
        {:ok, :http2_available, :alt_svc}

      true ->
        {:ok, :http1, :none}
    end
  end

  @doc """
  Creates HTTP/2 client preface for connection establishment.
  """
  def client_preface() do
    # HTTP/2 connection preface
    "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  end

  @doc """
  Creates initial SETTINGS frame for HTTP/2 connection.
  """
  def initial_settings() do
    %{
      header_table_size: 4096,
      # Disable server push by default
      enable_push: 0,
      max_concurrent_streams: 100,
      initial_window_size: 65535,
      max_frame_size: 16384,
      max_header_list_size: 8192
    }
  end

  # Private functions

  defp determine_upgrade_method(uri, opts) do
    cond do
      Keyword.get(opts, :prior_knowledge) == :http2 ->
        :prior_knowledge

      uri.scheme == "https" ->
        :alpn

      uri.scheme == "http" && Keyword.get(opts, :upgrade_method) == :h2c ->
        :h2c

      uri.scheme == "http" ->
        :upgrade_header

      true ->
        :none
    end
  end

  defp negotiate_with_alpn(uri, protocols, opts) do
    alpn_list = alpn_protocols(protocols)

    transport_opts =
      opts
      |> Keyword.get(:transport_options, [])
      |> Keyword.put(:alpn_advertised_protocols, alpn_list)

    case establish_tls_connection(uri, transport_opts) do
      {:ok, _socket, negotiated_protocol} ->
        protocol = alpn_to_protocol(negotiated_protocol)
        {:ok, protocol, %{method: :alpn, negotiated: negotiated_protocol}}

      {:error, reason} ->
        Logger.warning("ALPN negotiation failed: #{inspect(reason)}")
        {:ok, :http1, %{method: :alpn, error: reason}}
    end
  end

  defp negotiate_h2c_upgrade(uri, opts) do
    headers = create_h2c_upgrade_headers()

    case send_upgrade_request(uri, headers, opts) do
      {:ok, 101, response_headers} ->
        case parse_upgrade_response(response_headers) do
          {:ok, :http2, _} ->
            {:ok, :http2, %{method: :h2c, upgraded: true}}

          _ ->
            {:ok, :http1, %{method: :h2c, upgraded: false}}
        end

      {:ok, status, _headers} ->
        Logger.debug("h2c upgrade not supported, got status: #{status}")
        {:ok, :http1, %{method: :h2c, upgraded: false}}

      {:error, reason} ->
        Logger.warning("h2c upgrade failed: #{inspect(reason)}")
        {:ok, :http1, %{method: :h2c, error: reason}}
    end
  end

  defp check_upgrade_capability(uri, opts) do
    case send_options_request(uri, opts) do
      {:ok, _status, headers} ->
        case parse_upgrade_response(headers) do
          {:ok, :http2_available, _} ->
            {:ok, :http2, %{method: :upgrade_header, available: true}}

          _ ->
            {:ok, :http1, %{method: :upgrade_header, available: false}}
        end

      {:error, _reason} ->
        {:ok, :http1, %{method: :upgrade_header, check_failed: true}}
    end
  end

  defp protocol_to_alpn(:http2), do: "h2"
  defp protocol_to_alpn(:http1), do: "http/1.1"
  defp protocol_to_alpn(_), do: nil

  defp alpn_to_protocol("h2"), do: :http2
  defp alpn_to_protocol("http/1.1"), do: :http1
  defp alpn_to_protocol(_), do: :http1

  defp encode_http2_settings() do
    # Encode SETTINGS frame payload as base64url
    settings = initial_settings()

    payload =
      settings
      |> Enum.map(fn {key, value} ->
        id = setting_id(key)
        <<id::16, value::32>>
      end)
      |> IO.iodata_to_binary()

    Base.url_encode64(payload, padding: false)
  end

  defp setting_id(:header_table_size), do: 0x1
  defp setting_id(:enable_push), do: 0x2
  defp setting_id(:max_concurrent_streams), do: 0x3
  defp setting_id(:initial_window_size), do: 0x4
  defp setting_id(:max_frame_size), do: 0x5
  defp setting_id(:max_header_list_size), do: 0x6

  # Connection establishment helpers (simplified - actual implementation would use Mint)

  defp establish_tls_connection(_uri, _transport_opts) do
    # This would use Mint.HTTP.connect with proper TLS options
    # Simplified for demonstration
    {:ok, :fake_socket, "h2"}
  end

  defp send_upgrade_request(_uri, _headers, _opts) do
    # This would send actual HTTP request with upgrade headers
    # Simplified for demonstration
    {:ok, 101, [{"connection", "Upgrade"}, {"upgrade", "h2c"}]}
  end

  defp send_options_request(_uri, _opts) do
    # This would send OPTIONS request to check capabilities
    # Simplified for demonstration
    {:ok, 200, [{"alt-svc", "h2=\":443\""}]}
  end

  # Caching functions

  defp get_cached_protocol_info(host) do
    # In production, this would use ETS or similar
    # Simplified for demonstration
    case :ets.lookup(:protocol_cache, host) do
      [{^host, info}] -> {:ok, info}
      [] -> {:error, :not_found}
    end
  rescue
    ArgumentError -> {:error, :cache_not_initialized}
  end

  defp cache_protocol_info(host, info) do
    # In production, this would use ETS or similar
    try do
      :ets.insert(:protocol_cache, {host, info})
      :ok
    rescue
      ArgumentError ->
        # Create table if it doesn't exist
        :ets.new(:protocol_cache, [:set, :public, :named_table])
        :ets.insert(:protocol_cache, {host, info})
        :ok
    end
  end
end
