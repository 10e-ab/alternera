defmodule ReactiveProxy.Proxy.Http2ConnectionWorker do
  @moduledoc """
  Worker process that maintains a single HTTP/2 connection and handles requests.
  Each worker manages one connection to a specific {tenant, host, port} tuple.
  """

  use GenServer
  require Logger
  require Mint.HTTP2

  @idle_timeout :timer.minutes(5)
  @connect_timeout 5000
  @request_timeout 30000
  @ping_interval :timer.seconds(30)

  defmodule State do
    @moduledoc false
    defstruct [
      :conn,
      :tenant_id,
      :scheme,
      :host,
      :port,
      :conn_opts,
      :requests,
      :last_activity,
      :request_count
    ]
  end

  # Client API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Makes a request through this connection worker.
  """
  def request(worker, method, path, headers, body, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @request_timeout)
    GenServer.call(worker, {:request, method, path, headers, body, opts}, timeout + 1000)
  end

  @doc """
  Checks if the connection is still alive.
  """
  def alive?(worker) do
    GenServer.call(worker, :alive?)
  catch
    :exit, _ -> false
  end

  # GenServer callbacks

  def init(opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    scheme = Keyword.fetch!(opts, :scheme)
    host = Keyword.fetch!(opts, :host)
    port = Keyword.fetch!(opts, :port)
    conn_opts = Keyword.get(opts, :conn_opts, [])

    # Ensure HTTP/2 is preferred
    conn_opts = ensure_http2_opts(conn_opts, scheme)

    state = %State{
      tenant_id: tenant_id,
      scheme: scheme,
      host: host,
      port: port,
      conn_opts: conn_opts,
      requests: %{},
      last_activity: System.monotonic_time(:millisecond),
      request_count: 0
    }

    # Don't block on connection establishment - do it lazily on first request
    # Schedule idle check and ping
    Process.send_after(self(), :check_idle, @idle_timeout)
    Process.send_after(self(), :send_ping, @ping_interval)
    {:ok, state}
  end

  def handle_call({:request, method, path, headers, body, opts}, from, state) do
    state = %{state | last_activity: System.monotonic_time(:millisecond)}

    # Ensure we have a valid connection
    case ensure_connection(state) do
      {:ok, state} ->
        # Make the request
        case make_request(state, method, path, headers, body, from, opts) do
          {:ok, new_state} ->
            # Don't reply yet - will reply when we get the response
            {:noreply, new_state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:alive?, _from, state) do
    alive = state.conn != nil && Mint.HTTP.open?(state.conn)
    {:reply, alive, state}
  end

  def handle_info(:check_idle, state) do
    current_time = System.monotonic_time(:millisecond)
    idle_time = current_time - state.last_activity

    if idle_time > @idle_timeout && map_size(state.requests) == 0 do
      Logger.debug("Closing idle HTTP/2 connection to #{state.host}:#{state.port}")
      if state.conn, do: Mint.HTTP.close(state.conn)
      # Clean up ETS entry before stopping
      cleanup_ets_entry(state)
      {:stop, :normal, state}
    else
      # Schedule next check
      Process.send_after(self(), :check_idle, @idle_timeout)
      {:noreply, state}
    end
  end

  def handle_info(:send_ping, state) do
    # Send HTTP/2 ping to keep connection alive (only if we have an open HTTP/2 connection)
    state =
      case state.conn do
        %Mint.HTTP2{} = conn ->
          if Mint.HTTP.open?(conn) do
            case Mint.HTTP2.ping(conn) do
              {:ok, conn, _ref} ->
                %{state | conn: conn}

              {:error, conn, reason} ->
                # Ping failed, connection is dead
                Logger.debug(
                  "HTTP/2 ping failed for #{state.host}:#{state.port}: #{inspect(reason)}"
                )

                # Close the connection and mark it as nil so next request will reconnect
                try do
                  Mint.HTTP.close(conn)
                catch
                  _, _ -> :ok
                end

                %{state | conn: nil}
            end
          else
            # Connection not open - it's dead
            Logger.debug(
              "HTTP/2 connection to #{state.host}:#{state.port} is closed during ping check"
            )

            %{state | conn: nil}
          end

        _ ->
          # Not an HTTP/2 connection or no connection
          state
      end

    # If we have no active requests and no connection, shut down
    if state.conn == nil && map_size(state.requests) == 0 do
      Logger.debug(
        "Shutting down idle worker with dead connection for #{state.host}:#{state.port}"
      )

      # Clean up ETS entry before stopping
      cleanup_ets_entry(state)
      {:stop, :normal, state}
    else
      # Schedule next ping
      Process.send_after(self(), :send_ping, @ping_interval)
      {:noreply, state}
    end
  end

  def handle_info(message, state) do
    # Handle Mint messages only if we have a connection
    cond do
      state.conn == nil ->
        # No connection, ignore the message
        {:noreply, state}

      true ->
        case Mint.HTTP.stream(state.conn, message) do
          {:ok, conn, responses} ->
            state = %{state | conn: conn}
            state = handle_responses(state, responses)
            {:noreply, state}

          {:error, conn, %Mint.TransportError{reason: :closed}, responses} ->
            # Connection was closed by remote - this is normal for HTTP/2
            Logger.debug("HTTP/2 connection closed by remote server: #{state.host}:#{state.port}")
            # Handle any partial responses
            state = %{state | conn: conn}
            state = handle_responses(state, responses)
            # Close our end
            if state.conn, do: Mint.HTTP.close(state.conn)
            state = %{state | conn: nil}
            # Reply to pending requests with a retriable error
            state = reply_all_pending(state, {:error, :connection_closed})
            {:noreply, state}

          {:error, conn, reason, responses} ->
            Logger.warning("Connection error for #{state.host}:#{state.port}: #{inspect(reason)}")
            # Handle any partial responses
            state = %{state | conn: conn}
            state = handle_responses(state, responses)
            # Close the connection
            if state.conn, do: Mint.HTTP.close(state.conn)
            state = %{state | conn: nil}
            # Reply to all pending requests with error
            state = reply_all_pending(state, {:error, reason})
            {:noreply, state}

          :unknown ->
            # Not a message for our connection
            {:noreply, state}
        end
    end
  end

  # Private functions

  defp establish_connection(state) do
    Logger.debug("Establishing connection to #{state.scheme}://#{state.host}:#{state.port}")

    case Mint.HTTP.connect(state.scheme, state.host, state.port, state.conn_opts) do
      {:ok, conn} ->
        # Complete handshake if needed
        case complete_handshake(conn) do
          {:ok, conn} ->
            protocol = Mint.HTTP.protocol(conn)
            Logger.info("Connected to #{state.host}:#{state.port} using #{protocol}")
            {:ok, %{state | conn: conn}}

          {:error, reason} ->
            Logger.warning("Handshake failed for #{state.host}:#{state.port}: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp ensure_connection(state) do
    cond do
      state.conn == nil ->
        # No connection, establish one
        Logger.debug("Establishing new connection to #{state.host}:#{state.port}")

        case establish_connection(state) do
          {:ok, state} ->
            {:ok, state}

          {:error, reason} ->
            Logger.warning("Failed to establish connection: #{inspect(reason)}")
            {:error, reason}
        end

      Mint.HTTP.open?(state.conn) ->
        # Connection exists and is open
        {:ok, state}

      true ->
        # Connection exists but is closed, clean it up and reconnect
        Logger.debug("Connection closed, reconnecting to #{state.host}:#{state.port}")

        try do
          Mint.HTTP.close(state.conn)
        catch
          _, _ -> :ok
        end

        state = %{state | conn: nil}

        # Try to reconnect once
        case establish_connection(state) do
          {:ok, state} ->
            {:ok, state}

          {:error, reason} ->
            # If reconnection fails, we should shut down this worker
            Logger.warning("Failed to reconnect: #{inspect(reason)}, shutting down worker")
            {:error, reason}
        end
    end
  end

  defp make_request(state, method, path, headers, body, from, _opts) do
    # Convert method to string for HTTP/2
    method_string = method |> to_string() |> String.upcase()

    # Minimally encode the path - only encode characters that Mint absolutely cannot handle
    # but preserve existing encoding (%, +, etc.)
    safe_path = make_path_safe_for_mint(path)

    # Ensure proper headers
    headers = ensure_host_header(state.conn, headers, state.host, state.port)

    case Mint.HTTP.request(state.conn, method_string, safe_path, headers, body) do
      {:ok, conn, request_ref} ->
        # Store the request
        request_data = %{
          from: from,
          request_ref: request_ref,
          status: nil,
          headers: [],
          body: "",
          started_at: System.monotonic_time(:millisecond)
        }

        new_requests = Map.put(state.requests, request_ref, request_data)

        new_state = %{
          state
          | conn: conn,
            requests: new_requests,
            request_count: state.request_count + 1
        }

        {:ok, new_state}

      {:error, _conn, reason} ->
        {:error, reason}
    end
  end

  defp handle_responses(state, responses) do
    Enum.reduce(responses, state, fn response, acc_state ->
      handle_response(acc_state, response)
    end)
  end

  defp handle_response(state, {:status, request_ref, status}) do
    case Map.get(state.requests, request_ref) do
      nil ->
        state

      request_data ->
        updated_request = %{request_data | status: status}
        put_in(state.requests[request_ref], updated_request)
    end
  end

  defp handle_response(state, {:headers, request_ref, headers}) do
    case Map.get(state.requests, request_ref) do
      nil ->
        state

      request_data ->
        updated_request = %{request_data | headers: request_data.headers ++ headers}
        put_in(state.requests[request_ref], updated_request)
    end
  end

  defp handle_response(state, {:data, request_ref, data}) do
    case Map.get(state.requests, request_ref) do
      nil ->
        state

      request_data ->
        updated_request = %{request_data | body: request_data.body <> data}
        put_in(state.requests[request_ref], updated_request)
    end
  end

  defp handle_response(state, {:done, request_ref}) do
    case Map.get(state.requests, request_ref) do
      nil ->
        state

      request_data ->
        # Build the response
        protocol =
          case Mint.HTTP.protocol(state.conn) do
            :http2 -> "HTTP/2"
            :http1 -> "HTTP/1.1"
            _ -> "HTTP/1.1"
          end

        response = %{
          status: request_data.status,
          headers: request_data.headers,
          body: request_data.body,
          protocol: protocol,
          negotiated: Mint.HTTP.protocol(state.conn) == :http2,
          alpn_protocol: if(Mint.HTTP.protocol(state.conn) == :http2, do: "h2", else: "http/1.1"),
          multiplexed: Mint.HTTP.protocol(state.conn) == :http2,
          connection_reused: state.request_count > 1
        }

        # Reply to the caller
        GenServer.reply(request_data.from, {:ok, response})

        # Remove the request
        %{state | requests: Map.delete(state.requests, request_ref)}
    end
  end

  defp handle_response(state, {:error, request_ref, reason}) do
    case Map.get(state.requests, request_ref) do
      nil ->
        state

      request_data ->
        GenServer.reply(request_data.from, {:error, reason})
        %{state | requests: Map.delete(state.requests, request_ref)}
    end
  end

  defp handle_response(state, _other) do
    # Ignore other responses
    state
  end

  defp reply_all_pending(state, reply) do
    Enum.each(state.requests, fn {_ref, request_data} ->
      GenServer.reply(request_data.from, reply)
    end)

    %{state | requests: %{}}
  end

  defp complete_handshake(conn) do
    case conn do
      %Mint.HTTP2{state: :handshaking} ->
        complete_http2_handshake(conn)

      _ ->
        {:ok, conn}
    end
  end

  defp complete_http2_handshake(conn, timeout \\ 5000) do
    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, _responses} ->
            case conn do
              %Mint.HTTP2{state: :open} ->
                Logger.debug("HTTP/2 handshake completed successfully")
                {:ok, conn}

              %Mint.HTTP2{state: :handshaking} ->
                # Still handshaking, continue waiting
                complete_http2_handshake(conn, timeout)

              _ ->
                {:error, :unexpected_state}
            end

          {:error, _conn, reason, _responses} ->
            Logger.debug("HTTP/2 handshake error: #{inspect(reason)}")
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

  defp ensure_http2_opts(conn_opts, :https) do
    transport_opts = Keyword.get(conn_opts, :transport_opts, [])

    # Let Mint handle ALPN automatically - it does this when protocols is set
    transport_opts =
      transport_opts
      |> Keyword.put_new(:versions, [:"tlsv1.2", :"tlsv1.3"])
      |> Keyword.put_new(:verify, :verify_none)

    conn_opts
    |> Keyword.put(:transport_opts, transport_opts)
    |> Keyword.put(:mode, :active)
    |> Keyword.put(:protocols, [:http2, :http1])
  end

  defp ensure_http2_opts(conn_opts, _scheme) do
    conn_opts
    |> Keyword.put(:mode, :active)
    |> Keyword.put(:protocols, [:http1])
  end

  # Minimally encode path to make it safe for Mint
  # Only encode characters that URI.char_unescaped? returns false for
  # BUT preserve already-encoded sequences (like %20, %2B, etc.)
  defp make_path_safe_for_mint(path) do
    # Characters that URI.char_unescaped? returns false for (must be encoded)
    # Based on testing: { } < > | \ ^ ` space and control characters
    unsafe_chars = [
      # space
      {?\s, "%20"},
      # {
      {?{, "%7B"},
      # }
      {?}, "%7D"},
      # <
      {?<, "%3C"},
      # >
      {?>, "%3E"},
      # |
      {?|, "%7C"},
      # \
      {?\\, "%5C"},
      # ^
      {?^, "%5E"},
      # `
      {?`, "%60"},
      # "
      {?", "%22"},
      # tab
      {?\t, "%09"},
      # newline
      {?\n, "%0A"},
      # carriage return
      {?\r, "%0D"}
    ]

    # Convert to charlist for character-by-character processing
    chars = String.to_charlist(path)

    # Process each character
    result = process_chars_for_mint(chars, [], unsafe_chars)

    # Convert back to string
    IO.iodata_to_binary(result)
  end

  defp process_chars_for_mint([], acc, _unsafe), do: Enum.reverse(acc)

  # Handle percent-encoded sequences - preserve them as-is
  defp process_chars_for_mint([?%, c1, c2 | rest], acc, unsafe)
       when c1 in ?0..?9 or c1 in ?A..?F or
              (c1 in ?a..?f and
                 c2 in ?0..?9) or c2 in ?A..?F or c2 in ?a..?f do
    # Valid percent encoding, keep it
    process_chars_for_mint(rest, [c2, c1, ?% | acc], unsafe)
  end

  # Handle unsafe characters
  defp process_chars_for_mint([char | rest], acc, unsafe) do
    case List.keyfind(unsafe, char, 0) do
      {^char, encoded} ->
        # Unsafe character, add encoded version (as a reversed charlist to maintain order)
        encoded_chars = encoded |> String.to_charlist() |> Enum.reverse()
        process_chars_for_mint(rest, encoded_chars ++ acc, unsafe)

      nil ->
        # Safe character, keep as-is
        process_chars_for_mint(rest, [char | acc], unsafe)
    end
  end

  defp ensure_host_header(conn, headers, host, port) do
    case conn do
      %Mint.HTTP2{} ->
        # Remove Host header for HTTP/2
        Enum.reject(headers, fn {k, _v} ->
          String.downcase(k) == "host"
        end)

      _ ->
        # Ensure Host header for HTTP/1
        has_host =
          Enum.any?(headers, fn {k, _v} ->
            String.downcase(k) == "host"
          end)

        if has_host do
          headers
        else
          host_value = if port in [80, 443], do: host, else: "#{host}:#{port}"
          [{"host", host_value} | headers]
        end
    end
  end

  defp cleanup_ets_entry(state) do
    key = {state.tenant_id, state.scheme, state.host, state.port}
    :ets.delete(:tenant_http2_connections, key)
    Logger.debug("Cleaned up ETS entry for #{state.host}:#{state.port}")
  end

  # Cleanup on termination
  def terminate(_reason, state) do
    if state.conn, do: Mint.HTTP.close(state.conn)
    cleanup_ets_entry(state)
    :ok
  end
end
