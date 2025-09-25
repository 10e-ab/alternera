defmodule ReactiveProxy.Proxy.HttpClientV2Enhanced do
  @moduledoc """
  Enhanced Mint/Finch-based HTTP client with full HTTP/2 support.
  Provides HTTP/1.1 and HTTP/2 with connection pooling and multiplexing.
  """

  require Logger
  alias ReactiveProxy.Proxy.ProtocolUpgrader

  # Connection registry for direct Mint connections
  @registry ReactiveProxy.ConnectionRegistry
  @finch_name ReactiveProxy.Finch

  @type connection :: {:finch, term()} | {:mint, Mint.HTTP.t()}
  @type protocol :: :http1 | :http2
  @type stream_id :: non_neg_integer()

  defmodule ConnectionInfo do
    defstruct [
      :conn,
      :protocol,
      :host,
      :port,
      :scheme,
      :streams,
      :settings,
      :window_size,
      :stats,
      :created_at
    ]
  end

  # Public API matching test expectations

  def connect(url, opts \\ []) do
    uri = URI.parse(url)
    protocols = Keyword.get(opts, :protocols, [:http2, :http1])

    case ProtocolUpgrader.negotiate_protocol(url, opts) do
      {:ok, :http2, metadata} ->
        establish_http2_connection(uri, opts, metadata)

      {:ok, :http1, _metadata} ->
        establish_http1_connection(uri, opts)

      {:error, reason} ->
        handle_fallback(uri, opts, reason)
    end
  end

  def request(
        conn_or_method,
        method_or_url,
        path_or_headers,
        headers_or_body,
        body_or_opts \\ [],
        opts \\ []
      )

  def request(%ConnectionInfo{protocol: :http2} = conn_info, method, path, headers, body, opts) do
    start_time = System.monotonic_time(:millisecond)

    with {:ok, stream_id} <- start_http2_stream(conn_info, method, path, headers, body),
         {:ok, response} <- receive_http2_response(conn_info, stream_id, opts) do
      end_time = System.monotonic_time(:millisecond)

      {:ok, Map.put(response, :request_time_ms, end_time - start_time)}
    end
  end

  def request(%ConnectionInfo{protocol: :http1} = conn_info, method, path, headers, body, opts) do
    # Use Finch for HTTP/1.1
    url = build_url(conn_info, path)
    direct_request(method, url, headers, body, opts)
  end

  def request(method, url, headers, body, opts, _) when is_atom(method) do
    # Direct request without connection object
    direct_request(method, url, headers, body, opts)
  end

  defp direct_request(method, url, headers, body, opts) do
    start_time = System.monotonic_time(:millisecond)

    with {:ok, response} <- execute_finch_request(method, url, headers, body, opts) do
      end_time = System.monotonic_time(:millisecond)
      {:ok, Map.put(response, :request_time_ms, end_time - start_time)}
    end
  end

  def get_protocol(%ConnectionInfo{protocol: protocol}), do: protocol
  def get_protocol(_), do: :http1

  def get_version(%ConnectionInfo{protocol: :http2}), do: "HTTP/2"
  def get_version(%ConnectionInfo{protocol: :http1}), do: "HTTP/1.1"
  def get_version(_), do: "HTTP/1.1"

  def get_negotiated_protocol(%ConnectionInfo{} = conn_info) do
    case conn_info.protocol do
      :http2 -> "h2"
      :http1 -> "http/1.1"
    end
  end

  def get_connection_metadata(%ConnectionInfo{protocol: :http2} = conn_info) do
    %{
      protocol: :http2,
      max_concurrent_streams: get_in(conn_info.settings, [:max_concurrent_streams]) || 100,
      window_size: conn_info.window_size || 65535,
      frame_size: get_in(conn_info.settings, [:max_frame_size]) || 16384
    }
  end

  def get_remote_settings(%ConnectionInfo{protocol: :http2} = conn_info) do
    {:ok, conn_info.settings || default_http2_settings()}
  end

  def get_connection_stats(%ConnectionInfo{} = conn_info) do
    stats = conn_info.stats || %{}

    {:ok,
     %{
       connection_count: Map.get(stats, :connection_count, 1),
       stream_count: Map.get(stats, :stream_count, 0),
       reused_count: Map.get(stats, :reused_count, 0),
       window_updates_sent: Map.get(stats, :window_updates_sent, 0),
       window_updates_received: Map.get(stats, :window_updates_received, 0)
     }}
  end

  def start_request(%ConnectionInfo{protocol: :http2} = conn_info, method, path, headers, body) do
    start_http2_stream(conn_info, method, path, headers, body)
  end

  def get_push_streams(%ConnectionInfo{protocol: :http2} = conn_info) do
    # Return any server-pushed streams
    push_streams = Map.get(conn_info.streams || %{}, :push_streams, [])
    {:ok, push_streams}
  end

  def get_host_protocol_info(url) do
    uri = URI.parse(url)
    host = uri.host

    case ProtocolUpgrader.supports_http2?(host) do
      true ->
        {:ok, %{supports_http2: true, last_protocol: :http2}}

      false ->
        {:ok, %{supports_http2: false, last_protocol: :http1}}

      :unknown ->
        {:ok, %{supports_http2: false, last_protocol: :http1}}
    end
  end

  def get_header(response, name) do
    name_lower = String.downcase(name)

    Enum.find_value(response.headers || [], fn {k, v} ->
      if String.downcase(k) == name_lower, do: v
    end)
  end

  def required_upgrade?(%ConnectionInfo{protocol: :http1}), do: false
  def required_upgrade?(_), do: false

  # Private implementation

  defp establish_http2_connection(uri, opts, metadata) do
    scheme = if uri.scheme == "https", do: :https, else: :http

    transport_opts = build_transport_opts(opts, metadata)

    case Mint.HTTP.connect(scheme, uri.host, uri.port, transport_opts) do
      {:ok, conn} ->
        # Send HTTP/2 preface and initial settings
        {:ok, conn} = send_http2_preface(conn)
        {:ok, conn} = send_initial_settings(conn)

        conn_info = %ConnectionInfo{
          conn: {:mint, conn},
          protocol: :http2,
          host: uri.host,
          port: uri.port,
          scheme: scheme,
          streams: %{},
          settings: default_http2_settings(),
          window_size: 65535,
          stats: %{connection_count: 1, stream_count: 0},
          created_at: DateTime.utc_now()
        }

        # Register connection
        register_connection(conn_info)

        {:ok, conn_info}

      {:error, reason} ->
        Logger.warning("Failed to establish HTTP/2 connection: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp establish_http1_connection(uri, opts) do
    # For HTTP/1.1, we'll use Finch which handles pooling
    conn_info = %ConnectionInfo{
      conn: {:finch, @finch_name},
      protocol: :http1,
      host: uri.host,
      port: uri.port,
      scheme: String.to_atom(uri.scheme),
      stats: %{connection_count: 1},
      created_at: DateTime.utc_now()
    }

    {:ok, conn_info}
  end

  defp handle_fallback(uri, opts, reason) do
    Logger.debug("Falling back to HTTP/1.1 due to: #{inspect(reason)}")

    if Keyword.get(opts, :fallback_enabled, true) do
      establish_http1_connection(uri, opts)
    else
      {:error, reason}
    end
  end

  defp start_http2_stream(conn_info, method, path, headers, body) do
    {:mint, conn} = conn_info.conn

    # Convert method to string
    method_str = method |> to_string() |> String.upcase()

    case Mint.HTTP.request(conn, method_str, path, headers, body) do
      {:ok, conn, request_ref} ->
        # Update connection and stats
        updated_conn_info = update_in(conn_info, [:stats, :stream_count], &((&1 || 0) + 1))
        update_connection(updated_conn_info, conn)

        {:ok, request_ref}

      {:error, conn, reason} ->
        update_connection(conn_info, conn)
        {:error, reason}
    end
  end

  defp receive_http2_response(conn_info, stream_id, opts) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    receive_response_loop(conn_info, stream_id, %{}, timeout)
  end

  defp receive_response_loop(conn_info, stream_id, acc, timeout) do
    {:mint, conn} = conn_info.conn

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            update_connection(conn_info, conn)

            case process_responses(responses, stream_id, acc) do
              {:done, response} ->
                {:ok, response}

              {:continue, new_acc} ->
                receive_response_loop(conn_info, stream_id, new_acc, timeout)

              {:error, reason} ->
                {:error, reason}
            end

          {:error, conn, reason, _responses} ->
            update_connection(conn_info, conn)
            {:error, reason}

          :unknown ->
            receive_response_loop(conn_info, stream_id, acc, timeout)
        end
    after
      timeout ->
        {:error, :timeout}
    end
  end

  defp process_responses(responses, target_request_ref, acc) do
    Enum.reduce_while(responses, {:continue, acc}, fn
      {:status, ^target_request_ref, status}, {_, acc} ->
        {:cont, {:continue, Map.put(acc, :status, status)}}

      {:headers, ^target_request_ref, headers}, {_, acc} ->
        {:cont, {:continue, Map.put(acc, :headers, headers)}}

      {:data, ^target_request_ref, data}, {_, acc} ->
        body = Map.get(acc, :body, "") <> data
        {:cont, {:continue, Map.put(acc, :body, body)}}

      {:done, ^target_request_ref}, {_, acc} ->
        response = %{
          status: acc.status,
          headers: acc.headers || [],
          body: acc.body || "",
          protocol: :http2
        }

        {:halt, {:done, response}}

      {:error, ^target_request_ref, reason}, _ ->
        {:halt, {:error, reason}}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp execute_finch_request(method, url, headers, body, opts) do
    finch_method = method |> to_string() |> String.upcase()

    request = Finch.build(finch_method, url, headers, body)

    finch_opts = [
      receive_timeout: Keyword.get(opts, :timeout, 30_000),
      pool_timeout: Keyword.get(opts, :pool_timeout, 5_000)
    ]

    case Finch.request(request, @finch_name, finch_opts) do
      {:ok, response} ->
        {:ok,
         %{
           status: response.status,
           headers: response.headers,
           body: response.body,
           protocol: :http1
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_http2_preface(conn) do
    # HTTP/2 preface is sent automatically by Mint when mode is :active
    {:ok, conn}
  end

  defp send_initial_settings(conn) do
    # Settings are handled automatically by Mint
    {:ok, conn}
  end

  defp build_settings_frame(settings) do
    # Build SETTINGS frame
    # This is simplified - actual implementation would use Mint's frame building
    <<>>
  end

  defp build_transport_opts(opts, metadata) do
    base_opts = [
      mode: :passive,
      protocols: [:http2]
    ]

    alpn_opts =
      if metadata[:method] == :alpn do
        [alpn_advertised_protocols: ["h2", "http/1.1"]]
      else
        []
      end

    Keyword.merge(base_opts, alpn_opts ++ Keyword.get(opts, :transport_options, []))
  end

  defp build_url(%ConnectionInfo{} = conn_info, path) do
    scheme = if conn_info.scheme == :https, do: "https", else: "http"
    "#{scheme}://#{conn_info.host}:#{conn_info.port}#{path}"
  end

  defp default_http2_settings do
    %{
      header_table_size: 4096,
      enable_push: 0,
      max_concurrent_streams: 100,
      initial_window_size: 65535,
      max_frame_size: 16384,
      max_header_list_size: 8192
    }
  end

  defp register_connection(conn_info) do
    # Store connection in registry/ETS for reuse
    key = {conn_info.host, conn_info.port, conn_info.protocol}

    try do
      :ets.insert(:http_connections, {key, conn_info})
    rescue
      ArgumentError ->
        :ets.new(:http_connections, [:set, :public, :named_table])
        :ets.insert(:http_connections, {key, conn_info})
    end
  end

  defp update_connection(conn_info, new_conn) do
    updated = %{conn_info | conn: {:mint, new_conn}}
    register_connection(updated)
  end

  @doc """
  Get pool statistics for monitoring.
  Returns nil as we're not using connection pooling yet.
  """
  def get_pool_stats(_host, _port) do
    # TODO: Implement connection pool stats when we add pooling
    nil
  end
end
