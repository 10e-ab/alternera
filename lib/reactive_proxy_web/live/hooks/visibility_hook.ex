defmodule ReactiveProxyWeb.Live.Hooks.VisibilityHook do
  @moduledoc """
  A reusable LiveView hook that handles browser tab visibility changes.

  When the tab is hidden, it pauses timers and allows the process to hibernate.
  When the tab becomes visible again, it checks if enough time passed for
  hibernation to have occurred (default 15s). If so, shows a "woke up" indicator
  for 3 seconds before triggering a memory update.

  ## Usage

  In your LiveView mount:

      def mount(_params, _session, socket) do
        socket =
          socket
          |> VisibilityHook.attach(restart_timer: {:update_memory, 30_000})
          |> assign(:other_stuff, ...)

        {:ok, socket}
      end

  In your template, add the hook element and pass the assign:

      <div phx-hook="PageVisibility" id="page-visibility"></div>

      <Layouts.app
        navbar_hibernating={@woke_from_hibernation}
        ...
      >

  In your handle_info for the timer, check tab_hidden:

      def handle_info(:update_memory, socket) do
        # Don't reschedule if tab is hidden - allows hibernation
        unless socket.assigns.tab_hidden do
          Process.send_after(self(), :update_memory, @memory_check_interval)
        end
        {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
      end

  ## Options

  - `:on_hidden` - Optional callback function `(socket -> socket)` called when tab is hidden
  - `:on_visible` - Optional callback function `(socket -> socket)` called when tab becomes visible
  - `:indicator_timeout` - How long to show the "woke up" indicator in ms (default: 3000)
  - `:restart_timer` - Tuple of `{message, interval}` to restart a timer when tab becomes visible
  - `:hibernate_after` - Time in ms after which hibernation is assumed (default: 15000, matches LiveView default)
  """

  import Phoenix.LiveView
  import Phoenix.Component, only: [assign: 3]

  require Logger

  @default_indicator_timeout 3_000
  # Default LiveView hibernate_after is 15 seconds
  @default_hibernate_after 15_000

  @doc """
  Attaches the visibility hook to the socket.

  This sets up the necessary assigns and attaches event handlers for
  tab_hidden and tab_visible events.
  """
  def attach(socket, opts \\ []) do
    if connected?(socket) do
      socket
      |> assign(:tab_hidden, false)
      |> assign(:woke_from_hibernation, false)
      |> assign(:hidden_at, nil)
      |> assign(:visibility_hook_opts, opts)
      |> attach_hook(:visibility_events, :handle_event, &handle_event/3)
      |> attach_hook(:visibility_info, :handle_info, &handle_info/2)
    else
      socket
      |> assign(:tab_hidden, false)
      |> assign(:woke_from_hibernation, false)
      |> assign(:hidden_at, nil)
      |> assign(:visibility_hook_opts, opts)
    end
  end

  defp handle_event("tab_hidden", _params, socket) do
    Logger.debug("[VisibilityHook] Tab hidden - allowing hibernation")

    opts = socket.assigns[:visibility_hook_opts] || []

    socket =
      socket
      |> assign(:tab_hidden, true)
      |> assign(:hidden_at, System.monotonic_time(:millisecond))
      |> maybe_call_callback(opts[:on_hidden])

    {:halt, socket}
  end

  defp handle_event("tab_visible", _params, socket) do
    opts = socket.assigns[:visibility_hook_opts] || []
    was_hidden = socket.assigns.tab_hidden
    hidden_at = socket.assigns.hidden_at
    hibernated = check_hibernated(was_hidden, hidden_at, opts)

    log_visibility_change(was_hidden, hidden_at, hibernated, opts)

    # Update memory immediately
    {:memory, memory} = Process.info(self(), :memory)

    socket =
      socket
      |> assign(:tab_hidden, false)
      |> assign(:hidden_at, nil)
      |> assign(:memory_usage, format_memory(memory))
      |> assign(:woke_from_hibernation, hibernated)
      |> maybe_call_callback(opts[:on_visible])

    maybe_restart_timer(was_hidden, hibernated, opts)

    {:halt, socket}
  end

  defp handle_event(_event, _params, socket) do
    {:cont, socket}
  end

  defp check_hibernated(was_hidden, hidden_at, opts) do
    hibernate_after = opts[:hibernate_after] || @default_hibernate_after
    now = System.monotonic_time(:millisecond)
    elapsed = if hidden_at, do: now - hidden_at, else: 0

    was_hidden && hidden_at && elapsed >= hibernate_after
  end

  defp log_visibility_change(was_hidden, hidden_at, hibernated, opts) do
    hibernate_after = opts[:hibernate_after] || @default_hibernate_after
    now = System.monotonic_time(:millisecond)
    elapsed = if hidden_at, do: now - hidden_at, else: 0

    Logger.debug(
      "[VisibilityHook] Tab visible - was_hidden=#{was_hidden}, hidden_at=#{inspect(hidden_at)}, " <>
        "elapsed=#{elapsed}ms, hibernate_after=#{hibernate_after}ms, hibernated=#{hibernated}"
    )
  end

  defp maybe_restart_timer(false, _hibernated, _opts), do: :ok

  defp maybe_restart_timer(true, hibernated, opts) do
    case opts[:restart_timer] do
      {message, interval} when is_atom(message) ->
        timeout = opts[:indicator_timeout] || @default_indicator_timeout
        delay = if hibernated, do: timeout, else: interval
        Process.send_after(self(), message, delay)

      _ ->
        :ok
    end
  end

  defp handle_info(msg, socket) do
    # Check if this is the configured timer message (e.g., :update_memory)
    # If so, clear the "woke from hibernation" indicator
    opts = socket.assigns[:visibility_hook_opts] || []

    socket =
      case opts[:restart_timer] do
        {^msg, _interval} ->
          assign(socket, :woke_from_hibernation, false)

        _ ->
          socket
      end

    {:cont, socket}
  end

  defp maybe_call_callback(socket, nil), do: socket
  defp maybe_call_callback(socket, callback) when is_function(callback, 1), do: callback.(socket)

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"
end
