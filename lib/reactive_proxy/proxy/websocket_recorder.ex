defmodule ReactiveProxy.Proxy.WebSocketRecorder do
  @moduledoc """
  Records WebSocket sessions and messages to the database.
  Manages active session tracking and statistics.
  """
  require Logger

  alias ReactiveProxy.Proxy.{WebSocketSession, WebSocketMessage}
  alias ReactiveProxy.RateLimiting.RateLimitChecker

  use GenServer

  # 64KB inline threshold - same as HTTP exchanges
  @inline_threshold 64 * 1024

  # Client API

  @doc """
  Start the WebSocket recorder GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Record a new WebSocket session.
  """
  def record_session(attrs) do
    GenServer.call(__MODULE__, {:record_session, attrs})
  end

  @doc """
  Update session status to connected.
  """
  def record_connection(session_id, headers \\ %{}) do
    GenServer.cast(__MODULE__, {:update_connection, session_id, headers})
  end

  @doc """
  Record a WebSocket message.
  """
  def record_message(session_id, direction, message_type, payload) do
    GenServer.cast(__MODULE__, {:record_message, session_id, direction, message_type, payload})
  end

  @doc """
  Record session closure.
  """
  def record_close(session_id, code, reason) do
    GenServer.cast(__MODULE__, {:record_close, session_id, code, reason})
  end

  @doc """
  Get session statistics.
  """
  def get_session_stats(session_id) do
    GenServer.call(__MODULE__, {:get_stats, session_id})
  end

  @doc """
  Update traffic statistics for a session.
  """
  def update_stats(session_id, bytes_sent, bytes_received) do
    GenServer.cast(__MODULE__, {:update_stats, session_id, bytes_sent, bytes_received})
  end

  # GenServer callbacks

  @impl true
  def init(_opts) do
    # Store active sessions in memory for quick access
    state = %{
      sessions: %{},
      message_counters: %{},
      stats: %{}
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:record_session, attrs}, _from, state) do
    case create_session(attrs) do
      {:ok, session} ->
        new_state = put_in(state, [:sessions, session.session_id], session)
        new_state = put_in(new_state, [:message_counters, session.session_id], 0)

        new_state =
          put_in(new_state, [:stats, session.session_id], %{
            bytes_sent: 0,
            bytes_received: 0,
            messages_sent: 0,
            messages_received: 0
          })

        {:reply, {:ok, session}, new_state}

      {:error, reason} = error ->
        Logger.error("Failed to record WebSocket session: #{inspect(reason)}")
        {:reply, error, state}
    end
  end

  @impl true
  def handle_call({:get_stats, session_id}, _from, state) do
    stats = get_in(state, [:stats, session_id]) || %{}
    {:reply, stats, state}
  end

  @impl true
  def handle_cast({:update_connection, session_id, headers}, state) do
    if session = get_in(state, [:sessions, session_id]) do
      case update_session_connected(session, headers) do
        {:ok, updated_session} ->
          new_state = put_in(state, [:sessions, session_id], updated_session)
          {:noreply, new_state}

        {:error, reason} ->
          Logger.error("Failed to update session connection: #{inspect(reason)}")
          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:record_message, session_id, direction, message_type, payload}, state) do
    if session = get_in(state, [:sessions, session_id]) do
      # Check rate limit BEFORE recording
      case RateLimitChecker.check_websocket_limit(session.tenant_id) do
        {:ok, :record} ->
          # Get and increment message counter
          counter = get_in(state, [:message_counters, session_id]) || 0
          new_counter = counter + 1
          state = put_in(state, [:message_counters, session_id], new_counter)

          # Update stats
          payload_size = byte_size(payload)
          stats = get_in(state, [:stats, session_id]) || %{}

          updated_stats =
            case direction do
              :client_to_server ->
                %{
                  stats
                  | bytes_received: (stats[:bytes_received] || 0) + payload_size,
                    messages_received: (stats[:messages_received] || 0) + 1
                }

              :server_to_client ->
                %{
                  stats
                  | bytes_sent: (stats[:bytes_sent] || 0) + payload_size,
                    messages_sent: (stats[:messages_sent] || 0) + 1
                }

              _ ->
                stats
            end

          state = put_in(state, [:stats, session_id], updated_stats)

          # Record message to database asynchronously
          Task.start(fn ->
            # Store payload based on size and settings
            {payload_attrs, is_truncated} = store_payload(payload, session.tenant_id)

            create_message(
              Map.merge(
                %{
                  # This is the database ID
                  session_id: session.id,
                  direction: to_string(direction),
                  # message_type is used to select the action, then removed before passing to Ash
                  _message_type: to_string(message_type),
                  payload_size: payload_size,
                  payload_preview: generate_preview(payload),
                  sequence_number: new_counter,
                  is_truncated: is_truncated
                  # opcode and timestamp are set automatically by the Ash action
                },
                payload_attrs
              ),
              session.tenant_id
            )
          end)

          # Periodically update session stats in database
          if rem(new_counter, 10) == 0 do
            Task.start(fn ->
              update_session_stats(session, updated_stats)
            end)
          end

          {:noreply, state}

        {:error, :rate_limited, reason} ->
          # Rate limited - don't record message
          Logger.warning(
            "[WebSocketRecorder] Rate limited for tenant #{session.tenant_id}: #{reason}"
          )

          # Still update in-memory stats for monitoring
          payload_size = byte_size(payload)
          stats = get_in(state, [:stats, session_id]) || %{}

          updated_stats =
            case direction do
              :client_to_server ->
                %{stats | bytes_received: (stats[:bytes_received] || 0) + payload_size}

              :server_to_client ->
                %{stats | bytes_sent: (stats[:bytes_sent] || 0) + payload_size}

              _ ->
                stats
            end

          state = put_in(state, [:stats, session_id], updated_stats)

          {:noreply, state}
      end
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:record_close, session_id, code, reason}, state) do
    # Try to get session from memory first
    session = get_in(state, [:sessions, session_id])
    stats = get_in(state, [:stats, session_id]) || %{}

    # If not in memory, try to load from database
    session =
      session ||
        case WebSocketSession.get_by_session_id(session_id, authorize?: false) do
          {:ok, db_session} -> db_session
          _ -> nil
        end

    if session do
      case close_session(session, code, reason, stats) do
        {:ok, _updated_session} ->
          # Remove from active sessions (if it was in memory)
          new_state =
            state
            |> update_in([:sessions], &Map.delete(&1, session_id))
            |> update_in([:message_counters], &Map.delete(&1, session_id))
            |> update_in([:stats], &Map.delete(&1, session_id))

          {:noreply, new_state}

        {:error, reason} ->
          Logger.error("Failed to close session #{session_id}: #{inspect(reason)}")
          {:noreply, state}
      end
    else
      Logger.warning(
        "Attempted to close session #{session_id} but it was not found in memory or database"
      )

      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:update_stats, session_id, bytes_sent, bytes_received}, state) do
    if get_in(state, [:sessions, session_id]) do
      stats = get_in(state, [:stats, session_id]) || %{}

      updated_stats = %{
        stats
        | bytes_sent: (stats[:bytes_sent] || 0) + bytes_sent,
          bytes_received: (stats[:bytes_received] || 0) + bytes_received
      }

      new_state = put_in(state, [:stats, session_id], updated_stats)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  # Private functions

  defp create_session(attrs) do
    # Extract tenant_id for multi-tenant context
    tenant_id = Map.get(attrs, :tenant_id)

    Logger.debug("Creating WebSocket session with attrs: #{inspect(attrs)}")
    Logger.debug("Tenant ID for WebSocket session: #{inspect(tenant_id)}")

    # Ensure tenant_id is in the attributes for the changeset
    attrs_with_tenant = Map.put(attrs, :tenant_id, tenant_id)

    changeset = Ash.Changeset.for_create(WebSocketSession, :create, attrs_with_tenant)

    case Ash.create(changeset, tenant: tenant_id) do
      {:ok, session} ->
        # Broadcast the new session to LiveView subscribers
        broadcast_session_created(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to create WebSocket session: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_session_connected(session, headers) do
    changeset = Ash.Changeset.for_update(session, :connect, %{headers: headers})

    case Ash.update(changeset, tenant: session.tenant_id) do
      {:ok, session} ->
        # Broadcast session update to LiveView subscribers
        broadcast_session_updated(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to update session connection: #{inspect(error)}")
        {:error, error}
    end
  end

  defp update_session_stats(session, stats) do
    changeset = Ash.Changeset.for_update(session, :update_stats, stats)

    case Ash.update(changeset, tenant: session.tenant_id) do
      {:ok, session} ->
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to update session stats: #{inspect(error)}")
        {:error, error}
    end
  end

  defp close_session(session, code, reason, stats) do
    attrs =
      Map.merge(stats, %{
        close_code: code,
        close_reason: to_string(reason)
      })

    changeset = Ash.Changeset.for_update(session, :close_session, attrs)

    case Ash.update(changeset, tenant: session.tenant_id) do
      {:ok, session} ->
        # Broadcast session update to LiveView subscribers
        broadcast_session_updated(session)
        {:ok, session}

      {:error, error} ->
        Logger.error("Failed to close session: #{inspect(error)}")
        {:error, error}
    end
  end

  defp create_message(attrs, tenant_id) do
    # Determine the message type and use the appropriate create action
    message_type = Map.get(attrs, :_message_type, "text")

    # Remove _message_type from attrs as it's not accepted by the action
    attrs = Map.delete(attrs, :_message_type)

    # Use the appropriate create action based on message type
    action =
      case message_type do
        "text" -> :create_text_message
        "binary" -> :create_binary_message
        "close" -> :create_close_message
        "ping" -> :create_ping_message
        "pong" -> :create_pong_message
        _ -> :create
      end

    changeset = Ash.Changeset.for_create(WebSocketMessage, action, attrs)
    result = Ash.create(changeset, tenant: tenant_id)

    case result do
      {:ok, message} ->
        # Broadcast message creation to LiveView subscribers
        broadcast_message_created(message, tenant_id)
        message

      {:error, reason} ->
        Logger.error("Failed to record WebSocket message: #{inspect(reason)}")
        nil
    end
  end

  defp generate_preview(payload) when is_binary(payload) do
    if String.printable?(payload) do
      String.slice(payload, 0, 500)
    else
      "[Binary data: #{byte_size(payload)} bytes]"
    end
  end

  defp generate_preview(_), do: nil

  # Store payload based on size, settings, and masking requirements
  defp store_payload(payload, tenant_id) when is_binary(payload) do
    payload_size = byte_size(payload)

    # Apply masking first if configured
    masked_payload =
      if String.printable?(payload) do
        ReactiveProxy.DataMasker.mask_body(payload, tenant_id)
      else
        payload
      end

    cond do
      # Small payloads: store inline
      payload_size < @inline_threshold ->
        if String.printable?(masked_payload) do
          {%{payload_text: masked_payload, payload_storage_type: "inline_text"}, false}
        else
          {%{payload_binary: masked_payload, payload_storage_type: "inline_binary"}, false}
        end

      # Large payloads: check if domain is in save_large_payload_to_file_domains
      # For now, truncate to 64KB (file storage can be implemented later)
      true ->
        # TODO: Implement file storage for allowed domains
        # For now, truncate to inline threshold
        truncated = binary_part(masked_payload, 0, @inline_threshold)

        if String.printable?(truncated) do
          {%{payload_text: truncated, payload_storage_type: "inline_text"}, true}
        else
          {%{payload_binary: truncated, payload_storage_type: "inline_binary"}, true}
        end
    end
  end

  defp store_payload(_, _), do: {%{payload_storage_type: "inline_text"}, false}

  # Broadcast helper functions for real-time updates

  defp broadcast_session_created(session) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "proxy:#{session.tenant_id}:websocket_sessions",
      {:websocket_session_created, session}
    )
  end

  defp broadcast_session_updated(session) do
    Phoenix.PubSub.broadcast(
      ReactiveProxy.PubSub,
      "proxy:#{session.tenant_id}:websocket_sessions",
      {:websocket_session_updated, session}
    )
  end

  defp broadcast_message_created(message, tenant_id) do
    # Ensure tenant_id is a string
    tenant_id_str =
      case tenant_id do
        <<_::128>> -> Ecto.UUID.cast!(tenant_id)
        str when is_binary(str) -> str
      end

    # Build tenant-specific stream type
    stream_type = String.to_atom("websocket_messages_tenant_#{tenant_id_str}")

    ReactiveProxy.StreamBuffer.add_message(
      stream_type,
      {:websocket_message_created, message},
      %{tenant_id: tenant_id_str}
    )
  end
end
