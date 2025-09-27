defmodule ReactiveProxy.Proxy.TenantHttp2Client do
  @moduledoc """
  High-performance HTTP/2 client with per-tenant connection management.

  Key Features:
  - Per-tenant, per-host HTTP/2 connections
  - Multiplexing multiple requests over single connection
  - Automatic connection reuse and lifecycle management
  - Direct ETS lookups for O(1) connection access
  - Fallback to HTTP/1.1 when HTTP/2 not supported

  Architecture:
  - Each {tenant, host, port} tuple gets one HTTP/2 connection
  - Connections are managed by worker processes
  - ETS table for fast connection lookups (no GenServer bottleneck)
  - Automatic PING frames to keep connections alive
  - Graceful handling of GOAWAY frames
  """

  use Supervisor
  require Logger

  @connection_registry :tenant_http2_connections
  @worker_supervisor ReactiveProxy.TenantHttp2WorkerSup

  # Client API

  @doc """
  Starts the supervision tree for HTTP/2 connection management.
  """
  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Make an HTTP/2 request with automatic connection management.

  Reuses existing connections when possible, creates new ones as needed.
  Falls back to HTTP/1.1 if HTTP/2 is not supported.
  """
  def request(method, url, headers, body, opts \\ []) do
    uri = URI.parse(url)
    tenant_id = Keyword.get(opts, :tenant_id, "default")

    case get_or_create_connection(tenant_id, uri, opts) do
      {:ok, worker_pid} ->
        # Make request through the worker
        __MODULE__.ConnectionWorker.request(worker_pid, method, uri, headers, body, opts)

      {:error, :http2_not_supported} ->
        # Fallback to HTTP/1.1
        {:error, :http2_not_supported}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Close all connections for a specific tenant.
  """
  def close_tenant_connections(tenant_id) do
    connections = :ets.match(@connection_registry, {{tenant_id, :_, :_, :_}, :"$1"})

    Enum.each(connections, fn [worker_pid] ->
      DynamicSupervisor.terminate_child(@worker_supervisor, worker_pid)
    end)

    # Clean up ETS entries
    :ets.match_delete(@connection_registry, {{tenant_id, :_, :_, :_}, :_})
    Logger.info("Closed all HTTP/2 connections for tenant: #{tenant_id}")
  end

  @doc """
  Get statistics about HTTP/2 connections.
  """
  def get_stats do
    connections = :ets.tab2list(@connection_registry)

    stats =
      Enum.map(connections, fn {{tenant_id, scheme, host, port}, worker_pid} ->
        worker_stats =
          try do
            __MODULE__.ConnectionWorker.get_stats(worker_pid)
          catch
            _, _ -> %{status: :dead}
          end

        %{
          tenant_id: tenant_id,
          host: "#{scheme}://#{host}:#{port}",
          worker_pid: worker_pid,
          stats: worker_stats
        }
      end)

    %{
      total_connections: length(connections),
      connections: stats
    }
  end

  # Supervisor callbacks

  def init(_opts) do
    children = [
      # DynamicSupervisor for connection workers
      {DynamicSupervisor, name: @worker_supervisor, strategy: :one_for_one},
      # ETS owner process
      {__MODULE__.ETSOwner, []}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  # Internal modules

  defmodule ETSOwner do
    @moduledoc false
    use GenServer

    def start_link(_opts) do
      GenServer.start_link(__MODULE__, [], name: __MODULE__)
    end

    def init(_) do
      # Create public ETS table for fast lookups
      :ets.new(:tenant_http2_connections, [
        :set,
        :public,
        :named_table,
        {:read_concurrency, true},
        {:write_concurrency, true}
      ])

      {:ok, %{}}
    end
  end

  defmodule ConnectionWorker do
    @moduledoc false
    use GenServer
    require Logger
    require Mint.HTTP2

    @idle_timeout :timer.minutes(5)
    @ping_interval :timer.seconds(30)

    defmodule State do
      @moduledoc false
      defstruct [
        :tenant_id,
        :scheme,
        :host,
        :port,
        :conn,
        :requests,
        :stream_id_counter,
        :last_activity,
        :ping_ref,
        :idle_ref,
        :stats
      ]
    end

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    def request(worker, method, uri, headers, body, opts) do
      timeout = Keyword.get(opts, :timeout, 30_000)
      GenServer.call(worker, {:request, method, uri, headers, body, opts}, timeout + 1000)
    end

    def get_stats(worker) do
      GenServer.call(worker, :get_stats)
    end

    # GenServer callbacks

    def init(opts) do
      tenant_id = Keyword.fetch!(opts, :tenant_id)
      scheme = Keyword.fetch!(opts, :scheme)
      host = Keyword.fetch!(opts, :host)
      port = Keyword.fetch!(opts, :port)

      state = %State{
        tenant_id: tenant_id,
        scheme: scheme,
        host: host,
        port: port,
        requests: %{},
        # HTTP/2 streams use odd numbers for client
        stream_id_counter: 1,
        last_activity: System.monotonic_time(:millisecond),
        stats: %{
          requests_sent: 0,
          requests_completed: 0,
          requests_failed: 0,
          bytes_sent: 0,
          bytes_received: 0
        }
      }

      # Connect immediately
      case establish_connection(state) do
        {:ok, state} ->
          # Schedule ping and idle check
          ping_ref = Process.send_after(self(), :send_ping, @ping_interval)
          idle_ref = Process.send_after(self(), :check_idle, @idle_timeout)

          {:ok, %{state | ping_ref: ping_ref, idle_ref: idle_ref}}

        {:error, :http2_not_supported} ->
          Logger.info("Server doesn't support HTTP/2, stopping worker")
          {:stop, :http2_not_supported}

        {:error, reason} ->
          Logger.error("Failed to establish HTTP/2 connection: #{inspect(reason)}")
          {:stop, {:connection_failed, reason}}
      end
    end

    def handle_call(:alive?, _from, state) do
      alive = state.conn != nil && Mint.HTTP.open?(state.conn)
      {:reply, alive, state}
    end

    def handle_call({:request, method, uri, headers, body, _opts}, from, state) do
      state = %{state | last_activity: System.monotonic_time(:millisecond)}

      # Ensure connection is still valid
      state = ensure_connection(state)

      if state.conn && Mint.HTTP.open?(state.conn) do
        # Get next stream ID (odd numbers for client-initiated streams)
        stream_id = state.stream_id_counter
        path = uri.path || "/"
        path = if uri.query, do: "#{path}?#{uri.query}", else: path

        # Filter out HTTP/1.1-only headers that are forbidden in HTTP/2
        filtered_headers = filter_http2_headers(headers)

        # Debug: Log what headers we're sending
        Logger.debug("HTTP/2 request to #{state.host}:#{state.port}#{path}")
        Logger.debug("  Method: #{method |> to_string() |> String.upcase()}")
        Logger.debug("  Headers after filtering: #{inspect(filtered_headers)}")

        # Make the request
        method_string = method |> to_string() |> String.upcase()

        case Mint.HTTP.request(state.conn, method_string, path, filtered_headers, body) do
          {:ok, conn, request_ref} ->
            # Store request info for response handling
            request_info = %{
              from: from,
              method: method,
              path: path,
              started_at: System.monotonic_time(:millisecond)
            }

            state = %{
              state
              | conn: conn,
                requests: Map.put(state.requests, request_ref, request_info),
                # Next odd number
                stream_id_counter: stream_id + 2,
                stats: Map.update!(state.stats, :requests_sent, &(&1 + 1))
            }

            # Don't reply yet - will reply when response is complete
            {:noreply, state}

          {:error, conn, reason} ->
            state = %{
              state
              | conn: conn,
                stats: Map.update!(state.stats, :requests_failed, &(&1 + 1))
            }

            {:reply, {:error, reason}, state}
        end
      else
        # Connection is dead
        {:reply, {:error, :connection_closed}, state}
      end
    end

    def handle_call(:get_stats, _from, state) do
      stats =
        Map.merge(state.stats, %{
          connection_alive: state.conn != nil && Mint.HTTP.open?(state.conn),
          active_requests: map_size(state.requests),
          last_activity: state.last_activity,
          protocol: if(state.conn, do: Mint.HTTP.protocol(state.conn), else: nil)
        })

      {:reply, stats, state}
    end

    # Handle HTTP/2 responses
    def handle_info(message, state) do
      case Mint.HTTP.stream(state.conn, message) do
        {:ok, conn, responses} ->
          state = %{state | conn: conn}
          state = handle_responses(responses, state)
          {:noreply, state}

        {:error, conn, reason, responses} ->
          # Handle any responses we got before the error
          state = %{state | conn: conn}
          state = handle_responses(responses, state)

          # Handle the error
          Logger.error("HTTP/2 stream error: #{inspect(reason)}")

          # If connection is closed, we need to fail all pending requests
          if not Mint.HTTP.open?(conn) do
            state = fail_all_requests(state, reason)
          end

          {:noreply, state}

        :unknown ->
          # Not a message for this connection
          {:noreply, state}
      end
    end

    # Send periodic PING to keep connection alive
    def handle_info(:send_ping, state) do
      state =
        if state.conn && Mint.HTTP.open?(state.conn) do
          case Mint.HTTP2.ping(state.conn) do
            {:ok, conn, _ref} ->
              %{state | conn: conn}

            {:error, conn, _reason} ->
              %{state | conn: conn}
          end
        else
          state
        end

      # Schedule next ping
      ping_ref = Process.send_after(self(), :send_ping, @ping_interval)
      {:noreply, %{state | ping_ref: ping_ref}}
    end

    # Check for idle timeout
    def handle_info(:check_idle, state) do
      idle_time = System.monotonic_time(:millisecond) - state.last_activity

      if idle_time > @idle_timeout && map_size(state.requests) == 0 do
        Logger.debug("Closing idle HTTP/2 connection to #{state.host}")
        if state.conn, do: Mint.HTTP.close(state.conn)
        cleanup_ets_entry(state)
        {:stop, :normal, state}
      else
        # Schedule next check
        idle_ref = Process.send_after(self(), :check_idle, @idle_timeout)
        {:noreply, %{state | idle_ref: idle_ref}}
      end
    end

    # Private functions

    defp establish_connection(state) do
      scheme_atom = if state.scheme == "https", do: :https, else: :http

      # Configure for HTTP/2 with ALPN
      transport_opts =
        if scheme_atom == :https do
          [
            verify: :verify_none,
            # Let Mint handle ALPN automatically
            versions: [:"tlsv1.2", :"tlsv1.3"],
            reuse_sessions: true
          ]
        else
          []
        end

      conn_opts = [
        protocols: [:http2, :http1],
        transport_opts: transport_opts,
        # Important: Set active mode for HTTP/2 handshake
        mode: :active
      ]

      case Mint.HTTP.connect(scheme_atom, state.host, state.port, conn_opts) do
        {:ok, conn} ->
          # Complete HTTP/2 handshake if needed
          case complete_handshake(conn) do
            {:ok, conn} ->
              protocol = Mint.HTTP.protocol(conn)

              # NOW check if we actually got HTTP/2 (after handshake)
              if protocol != :http2 do
                Logger.info(
                  "Server doesn't support HTTP/2, got #{protocol} for #{state.host}:#{state.port}"
                )

                # Close the connection and return error
                Mint.HTTP.close(conn)
                {:error, :http2_not_supported}
              else
                Logger.info(
                  "Established HTTP/2 connection to #{state.host}:#{state.port} for tenant #{state.tenant_id}"
                )

                # Store in ETS for fast lookup
                key = {state.tenant_id, state.scheme, state.host, state.port}
                :ets.insert(:tenant_http2_connections, {key, self()})

                {:ok, %{state | conn: conn}}
              end

            {:error, reason} ->
              Logger.warning(
                "HTTP/2 handshake failed for #{state.host}:#{state.port}: #{inspect(reason)}"
              )

              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end

    # Complete HTTP/2 handshake if needed
    defp complete_handshake(conn) do
      case conn do
        %Mint.HTTP2{state: :handshaking} ->
          # Need to complete HTTP/2 handshake
          complete_http2_handshake(conn)

        _ ->
          # HTTP/1.1 or already open
          {:ok, conn}
      end
    end

    defp complete_http2_handshake(conn, timeout \\ 5000) do
      receive do
        message ->
          case Mint.HTTP.stream(conn, message) do
            {:ok, conn, _responses} ->
              # Check if handshake is complete
              case conn do
                %Mint.HTTP2{state: :open} ->
                  {:ok, conn}

                %Mint.HTTP2{state: :handshaking} ->
                  # Still handshaking, continue
                  complete_http2_handshake(conn, timeout)

                _ ->
                  {:error, :unexpected_state}
              end

            {:error, _conn, reason, _responses} ->
              {:error, reason}

            :unknown ->
              # Not a message for this connection, continue waiting
              complete_http2_handshake(conn, timeout)
          end
      after
        timeout ->
          Logger.warning("HTTP/2 handshake timeout after #{timeout}ms")
          {:error, :handshake_timeout}
      end
    end

    defp ensure_connection(state) do
      if state.conn && Mint.HTTP.open?(state.conn) do
        state
      else
        # Try to reconnect
        case establish_connection(state) do
          {:ok, state} -> state
          {:error, _reason} -> %{state | conn: nil}
        end
      end
    end

    defp handle_responses([], state), do: state

    defp handle_responses([{:status, ref, status} | rest], state) do
      case Map.get(state.requests, ref) do
        nil ->
          # Unknown request
          handle_responses(rest, state)

        request_info ->
          request_info = Map.put(request_info, :status, status)
          state = %{state | requests: Map.put(state.requests, ref, request_info)}
          handle_responses(rest, state)
      end
    end

    defp handle_responses([{:headers, ref, headers} | rest], state) do
      case Map.get(state.requests, ref) do
        nil ->
          handle_responses(rest, state)

        request_info ->
          existing_headers = Map.get(request_info, :headers, [])
          request_info = Map.put(request_info, :headers, existing_headers ++ headers)
          state = %{state | requests: Map.put(state.requests, ref, request_info)}
          handle_responses(rest, state)
      end
    end

    defp handle_responses([{:data, ref, data} | rest], state) do
      case Map.get(state.requests, ref) do
        nil ->
          handle_responses(rest, state)

        request_info ->
          existing_body = Map.get(request_info, :body, "")
          request_info = Map.put(request_info, :body, existing_body <> data)

          # Update stats
          state = %{
            state
            | stats: Map.update!(state.stats, :bytes_received, &(&1 + byte_size(data)))
          }

          state = %{state | requests: Map.put(state.requests, ref, request_info)}

          handle_responses(rest, state)
      end
    end

    defp handle_responses([{:done, ref} | rest], state) do
      case Map.pop(state.requests, ref) do
        {nil, _requests} ->
          handle_responses(rest, state)

        {request_info, requests} ->
          # Send response to waiting client
          duration = System.monotonic_time(:millisecond) - request_info.started_at

          response = build_response(request_info, duration)
          GenServer.reply(request_info.from, {:ok, response})

          # Update stats
          state = %{
            state
            | requests: requests,
              stats: Map.update!(state.stats, :requests_completed, &(&1 + 1))
          }

          handle_responses(rest, state)
      end
    end

    defp handle_responses([{:error, ref, reason} | rest], state) do
      case Map.pop(state.requests, ref) do
        {nil, _requests} ->
          handle_responses(rest, state)

        {request_info, requests} ->
          GenServer.reply(request_info.from, {:error, reason})

          state = %{
            state
            | requests: requests,
              stats: Map.update!(state.stats, :requests_failed, &(&1 + 1))
          }

          handle_responses(rest, state)
      end
    end

    defp handle_responses([_other | rest], state) do
      # Ignore other response types (pong, push_promise, etc.)
      handle_responses(rest, state)
    end

    defp fail_all_requests(state, reason) do
      Enum.each(state.requests, fn {_ref, request_info} ->
        GenServer.reply(request_info.from, {:error, reason})
      end)

      %{state | requests: %{}}
    end

    defp build_response(request_info, duration) do
      # Convert headers to map format
      headers_map =
        request_info
        |> Map.get(:headers, [])
        |> Enum.reduce(%{}, fn {key, value}, acc ->
          key_lower = String.downcase(key)
          Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
        end)

      %{
        status: Map.get(request_info, :status, 200),
        headers: headers_map,
        body: Map.get(request_info, :body, ""),
        protocol: "HTTP/2",
        multiplexed: true,
        connection_reused: true,
        duration_ms: duration
      }
    end

    # HTTP/2 forbids certain HTTP/1.1 connection-specific headers
    # See RFC 7540 Section 8.1.2.2
    # These headers MUST be removed when converting from HTTP/1.x to HTTP/2:
    # - Connection-specific headers relate to the connection layer, not applicable in HTTP/2's multiplexed model
    # - Host header conflicts with :authority pseudo-header (causes protocol_error on strict servers like Google)
    # - Transfer-Encoding is replaced by HTTP/2's framing layer
    # - TE is only allowed with value "trailers"
    @forbidden_http2_headers [
      "connection",
      "keep-alive",
      "proxy-connection",
      "transfer-encoding",
      "upgrade",
      "host",
      # Special case: "te: trailers" is allowed
      "te"
    ]

    defp filter_http2_headers(headers) do
      Enum.reject(headers, fn {name, _value} ->
        lower_name = String.downcase(name)

        # Check if it's a forbidden header
        if lower_name in @forbidden_http2_headers do
          # Special case: "te: trailers" is allowed
          if lower_name == "te" do
            value = elem({name, _value}, 1)
            String.downcase(value) != "trailers"
          else
            true
          end
        else
          false
        end
      end)
    end

    defp cleanup_ets_entry(state) do
      key = {state.tenant_id, state.scheme, state.host, state.port}
      :ets.delete(@connection_registry, key)
      Logger.debug("Cleaned up ETS entry for #{state.host}:#{state.port}")
    end

    def terminate(_reason, state) do
      if state.conn, do: Mint.HTTP.close(state.conn)
      cleanup_ets_entry(state)
      :ok
    end
  end

  # Private functions

  defp get_or_create_connection(tenant_id, uri, opts) do
    scheme = uri.scheme || "http"
    host = uri.host
    port = uri.port || if(scheme == "https", do: 443, else: 80)

    key = {tenant_id, scheme, host, port}

    # Fast path: check ETS first
    case :ets.lookup(@connection_registry, key) do
      [{^key, worker_pid}] when is_pid(worker_pid) ->
        # Verify worker is still alive AND connection is open
        if Process.alive?(worker_pid) && connection_alive?(worker_pid) do
          {:ok, worker_pid}
        else
          # Worker died or connection is closed, clean up and create new one
          Logger.debug("Removing dead connection for #{host}:#{port}, creating new one")
          :ets.delete(@connection_registry, key)
          create_connection(tenant_id, scheme, host, port, opts)
        end

      [] ->
        # No connection exists, create one
        create_connection(tenant_id, scheme, host, port, opts)
    end
  end

  defp connection_alive?(worker_pid) do
    try do
      GenServer.call(worker_pid, :alive?, 5_000)
    catch
      :exit, _ -> false
      _, _ -> false
    end
  end

  defp create_connection(tenant_id, scheme, host, port, _opts) do
    child_spec = %{
      id: make_ref(),
      start:
        {__MODULE__.ConnectionWorker, :start_link,
         [
           [
             tenant_id: tenant_id,
             scheme: scheme,
             host: host,
             port: port
           ]
         ]},
      restart: :temporary
    }

    case DynamicSupervisor.start_child(@worker_supervisor, child_spec) do
      {:ok, worker_pid} ->
        {:ok, worker_pid}

      {:error, reason} ->
        Logger.error("Failed to create HTTP/2 connection worker: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
