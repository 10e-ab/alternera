defmodule ReactiveProxyWeb.ProxyMonitor.StreamHelpers do
  @moduledoc """
  StreamBuffer subscription and batch processing helpers for ProxyMonitor tabs.

  This module provides utilities for subscribing to real-time updates via
  StreamBuffer, processing batched messages, and managing stream subscriptions
  across tab switches.
  """

  require Logger

  @doc """
  Returns the stream types for a given tab and tenant.

  Each tab subscribes to specific stream types. This function maps
  tab names to their corresponding tenant-specific stream type atoms.
  """
  def streams_for_tab(tab, tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    base_streams =
      case tab do
        "recorded" ->
          ["http_exchanges"]

        "websocket" ->
          ["websocket_messages"]

        "websocket_messages" ->
          ["websocket_messages"]

        "ssl_errors" ->
          ["certificate_errors"]

        "applied_rules" ->
          ["rule_executions"]

        "passthrough" ->
          ["passthrough_stats"]

        _ ->
          Logger.warning("[StreamHelpers] Unknown tab '#{tab}', no streams to subscribe")
          []
      end

    Enum.map(base_streams, fn base ->
      String.to_atom("#{base}_tenant_#{tenant_id_str}")
    end)
  end

  @doc """
  Subscribes to StreamBuffer for the given streams.

  Returns a monitor reference for the StreamBuffer process.

  Options:
  - `:paused` - Whether streams start paused (default: false)
  - `:active_tab` - Current active tab for filtering
  """
  def subscribe(streams, subscriber_pid, opts \\ []) when is_list(streams) do
    paused = Keyword.get(opts, :paused, false)
    active_tab = Keyword.get(opts, :active_tab)

    ReactiveProxy.StreamBuffer.subscribe(
      streams,
      subscriber_pid,
      paused: paused,
      active_tab: active_tab
    )

    # Return monitor reference for crash detection
    Process.monitor(ReactiveProxy.StreamBuffer)
  end

  @doc """
  Unsubscribes from StreamBuffer.
  """
  def unsubscribe(subscriber_pid) do
    ReactiveProxy.StreamBuffer.unsubscribe(subscriber_pid)
  end

  @doc """
  Updates pause state for given streams.
  """
  def update_pause_state(subscriber_pid, streams, paused) when is_list(streams) do
    Enum.each(streams, fn stream_type ->
      ReactiveProxy.StreamBuffer.update_pause_state(subscriber_pid, stream_type, paused)
    end)
  end

  def update_pause_state(subscriber_pid, stream_type, paused) when is_atom(stream_type) do
    ReactiveProxy.StreamBuffer.update_pause_state(subscriber_pid, stream_type, paused)
  end

  @doc """
  Updates active streams when switching tabs.
  """
  def update_active_streams(subscriber_pid, streams) when is_list(streams) do
    ReactiveProxy.StreamBuffer.update_active_streams(subscriber_pid, streams)
  end

  @doc """
  Extracts base stream type from tenant-specific stream type.

  Example:
      extract_base_type(:http_exchanges_tenant_abc123)
      # => :http_exchanges
  """
  def extract_base_type(stream_type) when is_atom(stream_type) do
    stream_type
    |> Atom.to_string()
    |> String.split("_tenant_")
    |> List.first()
    |> String.to_atom()
  end

  @doc """
  Logs dropped messages warning if threshold exceeded.
  """
  def maybe_log_dropped_messages(stream_type, dropped_count, threshold \\ 10) do
    if dropped_count > threshold do
      Logger.warning(
        "[StreamHelpers] StreamBuffer dropped #{dropped_count} messages for #{stream_type}"
      )
    end
  end

  @doc """
  Handles StreamBuffer crash by resubscribing.

  Call this from handle_info({:DOWN, ref, :process, pid, reason}, socket)
  when the ref matches the StreamBuffer monitor reference.
  """
  def handle_stream_buffer_crash(socket, reason, tenant_id, active_tab, opts \\ []) do
    Logger.error("[StreamHelpers] StreamBuffer crashed: #{inspect(reason)} - resubscribing...")

    # Small delay to allow StreamBuffer to restart
    Process.sleep(100)

    streams = streams_for_tab(active_tab, tenant_id)
    paused = Keyword.get(opts, :paused, false)

    new_ref = subscribe(streams, self(), paused: paused, active_tab: active_tab)

    Phoenix.Component.assign(socket, :stream_buffer_ref, new_ref)
  end

  @doc """
  Processes a stream batch by dispatching to the appropriate handler.

  The `handlers` map should have base stream type atoms as keys and
  handler functions as values. Each handler receives (socket, message).

  Example:
      handlers = %{
        http_exchanges: &process_http_exchange/2,
        certificate_errors: &process_certificate_error/2
      }
      process_batch(socket, :http_exchanges_tenant_abc, batch, handlers)
  """
  def process_batch(socket, stream_type, batch, handlers) when is_map(handlers) do
    base_type = extract_base_type(stream_type)

    case Map.get(handlers, base_type) do
      nil ->
        Logger.debug("[StreamHelpers] No handler for stream type: #{base_type}")
        socket

      handler when is_function(handler, 2) ->
        Enum.reduce(batch.messages, socket, fn message, acc_socket ->
          handler.(acc_socket, message)
        end)
    end
  end

  @doc """
  Forwards batch messages to handle_info by sending to self().

  Use this for simpler cases where you want to reuse existing handle_info handlers.
  """
  def forward_batch_to_handle_info(batch, message_wrapper) when is_function(message_wrapper, 1) do
    Enum.each(batch.messages, fn message ->
      send(self(), message_wrapper.(message))
    end)
  end

  # Private helpers

  defp normalize_tenant_id(nil), do: nil

  defp normalize_tenant_id(<<_::128>> = binary_uuid) do
    Ecto.UUID.cast!(binary_uuid)
  end

  defp normalize_tenant_id(str) when is_binary(str), do: str
end
