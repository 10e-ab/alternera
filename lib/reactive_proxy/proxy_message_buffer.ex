defmodule ReactiveProxy.ProxyMessageBuffer do
  @moduledoc """
  A GenServer that buffers proxy messages and sends batched updates to LiveViews.
  This isolates the LiveView from high-frequency message processing.
  """
  use GenServer

  require Logger

  # Client API

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  def add_request(request) do
    GenServer.cast(__MODULE__, {:new_request, request})
  end

  def add_response(request, response) do
    GenServer.cast(__MODULE__, {:new_response, request, response})
  end

  def subscribe_liveview(pid, paused \\ false) do
    GenServer.call(__MODULE__, {:subscribe, pid, paused})
  end

  def update_pause_state(pid, paused) do
    GenServer.cast(__MODULE__, {:update_pause, pid, paused})
  end

  def unsubscribe_liveview(pid) do
    GenServer.cast(__MODULE__, {:unsubscribe, pid})
  end

  # Server Implementation

  @impl true
  def init(_opts) do
    # Process batch every 100ms
    Process.send_after(self(), :process_batch, 100)

    state = %{
      request_buffer: [],
      response_buffer: [],
      # pid => %{paused: boolean}
      subscribers: %{},
      message_count: 0
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:subscribe, pid, paused}, _from, state) do
    # Monitor the LiveView process so we can clean up when it dies
    Process.monitor(pid)

    new_subscribers = Map.put(state.subscribers, pid, %{paused: paused})
    new_state = %{state | subscribers: new_subscribers}

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_cast({:new_request, request}, state) do
    # Only buffer if we have active (non-paused) subscribers
    active_subscribers = count_active_subscribers(state.subscribers)

    if active_subscribers > 0 and state.message_count < 500 do
      new_state = %{
        state
        | request_buffer: [request | state.request_buffer],
          message_count: state.message_count + 1
      }

      {:noreply, new_state}
    else
      # Drop message if no active subscribers or buffer is full
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:new_response, request, response}, state) do
    # Only buffer if we have active (non-paused) subscribers
    active_subscribers = count_active_subscribers(state.subscribers)

    if active_subscribers > 0 and state.message_count < 500 do
      new_state = %{
        state
        | response_buffer: [{request, response} | state.response_buffer],
          message_count: state.message_count + 1
      }

      {:noreply, new_state}
    else
      # Drop message if no active subscribers or buffer is full
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:update_pause, pid, paused}, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        {:noreply, state}

      _subscriber ->
        new_subscribers = Map.put(state.subscribers, pid, %{paused: paused})
        new_state = %{state | subscribers: new_subscribers}
        {:noreply, new_state}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid}, state) do
    new_subscribers = Map.delete(state.subscribers, pid)
    new_state = %{state | subscribers: new_subscribers}
    {:noreply, new_state}
  end

  @impl true
  def handle_info(:process_batch, state) do
    # Send batched updates to active subscribers
    active_subscribers = get_active_subscribers(state.subscribers)

    if length(active_subscribers) > 0 and
         (length(state.request_buffer) > 0 or length(state.response_buffer) > 0) do
      # Prepare batch update
      batch = %{
        requests: Enum.reverse(state.request_buffer),
        responses: Enum.reverse(state.response_buffer),
        timestamp: System.system_time(:millisecond)
      }

      # Send to all active subscribers
      Enum.each(active_subscribers, fn pid ->
        send(pid, {:proxy_batch_update, batch})
      end)

      # Clear buffers
      new_state = %{
        state
        | request_buffer: [],
          response_buffer: [],
          message_count: 0
      }

      Logger.debug(
        "Sent batch update to #{length(active_subscribers)} LiveViews: #{length(batch.requests)} requests, #{length(batch.responses)} responses"
      )

      {:noreply, new_state}
    else
      # Clear buffers even if no active subscribers to prevent memory buildup
      new_state = %{
        state
        | request_buffer: [],
          response_buffer: [],
          message_count: 0
      }

      {:noreply, new_state}
    end

    # Schedule next batch
    Process.send_after(self(), :process_batch, 100)
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    # Clean up when a LiveView process dies
    new_subscribers = Map.delete(state.subscribers, pid)
    new_state = %{state | subscribers: new_subscribers}
    {:noreply, new_state}
  end

  # Helper functions

  defp count_active_subscribers(subscribers) do
    subscribers
    |> Enum.count(fn {_pid, %{paused: paused}} -> !paused end)
  end

  defp get_active_subscribers(subscribers) do
    subscribers
    |> Enum.filter(fn {_pid, %{paused: paused}} -> !paused end)
    |> Enum.map(fn {pid, _} -> pid end)
  end
end
