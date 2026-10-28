defmodule AlterneraProxy.Proxy.SocketMonitor do
  @moduledoc """
  Monitors open ports (sockets, file handles, spawned processes) and warns about potential leaks.

  Uses Erlang's `Port.list()` for cross-platform monitoring without external dependencies.

  ## Why CRITICAL needs a sustained window

  A proxy's job is holding connections, so a high port count is not by itself a
  leak — load tests and conformance runs routinely push this process past 3000
  ports and back to a few hundred within a minute. Alerting on the instantaneous
  count made every such run emit CRITICAL, and an alarm that fires during normal
  operation is one nobody reads.

  What actually distinguishes a leak is that it never drains. So CRITICAL fires
  only when *every* sample in the trailing window is above the threshold — the
  count went up and stayed up. A spike, however large, is reported at `:warning`
  by the high-port-count branch instead.

  ## Notifying the operator

  Because that CRITICAL means "this will not fix itself", it also raises a
  persistent notification (`AlterneraProxy.Monitoring.SystemNotifications`) so
  it reaches someone who is not tailing logs, and clears it when the count
  comes back down.

  Only *changes* touch the database — in both directions. A healthy node ticks
  this every 30 seconds forever and must not pay for a write each time, and
  neither should a node in the middle of a leak: the reported count is
  bucketed, so a steady leak writes once rather than on every tick. The one
  extra write is a reconciling clear on the first healthy tick after boot,
  which retires a notification left behind by a previous run whose leak is
  gone.

  The notification side is disabled in the test environment
  (`:socket_monitor_notifications`): the monitor is supervised for the whole
  suite, and its writes would come from a process the ExUnit sandbox never
  checked out.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Settings.Defaults

  @notification_ref "system:ports_not_draining"

  # The notification message reports the count rounded down to this, so a
  # count that jitters within a bucket does not rewrite the row every tick.
  @count_bucket 500

  defp check_interval,
    do: Defaults.monitoring(:socket_check_interval_ms, 30_000)

  defp warning_threshold,
    do: Defaults.monitoring(:socket_warning_threshold, 500)

  defp critical_threshold,
    do: Defaults.monitoring(:socket_critical_threshold, 1_000)

  # Samples that must ALL exceed the critical threshold before it is a leak.
  # 20 samples at the default 30s interval = 10 minutes of never draining.
  # Clamped to >= 1: a window of 1 is the instantaneous check, and anything
  # lower would make Enum.take/2 return [] (or, when negative, the OLDEST
  # samples), which Enum.min/1 cannot evaluate.
  defp sustained_samples,
    do: max(Defaults.monitoring(:socket_sustained_samples, 20), 1)

  defp notifications_enabled?,
    do: Defaults.monitoring(:socket_monitor_notifications, true)

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  @doc """
  Returns the current port count.
  """
  def port_count do
    length(Port.list())
  end

  @impl true
  def init(_state) do
    # Schedule first check
    Process.send_after(self(), :check_ports, check_interval())
    {:ok, %{recent: [], notified?: false, boot_reconciled?: false}}
  end

  @impl true
  def handle_info(:check_ports, state) do
    # A test pins the count through state: the real count of a test VM can
    # sit on a message-bucket boundary and flip the message between ticks.
    # Nothing else writes this key.
    count = Map.get_lazy(state, :port_count_override, &port_count/0)
    critical = critical_threshold()
    warning = warning_threshold()
    interval = check_interval()
    sustained = sustained_samples()

    # Map.get, not state.recent: a hot reload can hand us the pre-window state.
    window = Enum.take([count | Map.get(state, :recent, [])], sustained)

    state =
      cond do
        sustained_over?(window, sustained, critical) ->
          minutes = div(sustained * interval, 60_000)

          Logger.error(
            "[SocketMonitor] CRITICAL: #{count} ports open and never below " <>
              "#{critical} for the last #{sustained} samples (~#{minutes} min) — not draining"
          )

          log_port_sample()
          raise_notification(state, count, critical, minutes)

        # Still elevated, but the window is no longer all-critical: a sample
        # dipped under the threshold, so the count IS draining. The
        # notification's own claim — "has not dropped below N" — is false the
        # moment that happens, so it clears here too. Leaving it standing left
        # stale text (old count, old duration) in the banner until the count
        # either fell all the way to the warning threshold or climbed back into
        # a fresh critical window.
        count > warning ->
          Logger.warning("[SocketMonitor] High port count: #{count} (threshold: #{warning})")
          clear_notification(state)

        true ->
          Logger.debug("[SocketMonitor] Port count normal: #{count}")
          clear_notification(state)
      end

    # Schedule next check
    Process.send_after(self(), :check_ports, interval)
    {:noreply, Map.put(state, :recent, window)}
  end

  # Handle legacy message name for backwards compatibility
  def handle_info(:check_sockets, state) do
    handle_info(:check_ports, state)
  end

  # Only a full window counts: after a restart we have no history, and a leak
  # that has run for under a window is still climbing and will trip the next one.
  defp sustained_over?(window, sustained, critical) do
    length(window) >= sustained and Enum.min(window) > critical
  end

  defp raise_notification(state, count, critical, minutes) do
    if notifications_enabled?() do
      message = leak_message(count, critical, minutes)

      # Write only when what the operator reads would actually change. The
      # exact count moves on nearly every tick even during a steady leak, so
      # embedding it verbatim meant a DB write and a PubSub broadcast every
      # 30 seconds for the whole incident — every super-admin banner
      # re-rendering each time — in precisely the situation where the monitor
      # should be cheapest. The count is bucketed for the message and kept
      # exact in the log line.
      if message == Map.get(state, :last_message) do
        state
      else
        result =
          SystemNotifications.upsert(
            @notification_ref,
            :error,
            "Port count not draining",
            message,
            metadata: %{"count" => count, "threshold" => critical, "window_minutes" => minutes}
          )

        # Only a write that landed may be remembered. Recording the intent
        # would let the guard above skip the retry on every later tick, so a
        # single failed write would leave a live leak unreported until the
        # count crossed into a new bucket or the node restarted — and a
        # healthy tick, which is the other way out, is precisely what a leak
        # never produces. `:acknowledged` counts as landed: the row is there
        # and an operator silenced it.
        case result do
          :error -> state
          _written -> state |> Map.put(:notified?, true) |> Map.put(:last_message, message)
        end
      end
    else
      state
    end
  end

  defp leak_message(count, critical, minutes) do
    bucket = div(count, @count_bucket) * @count_bucket

    "More than #{bucket} ports are open and the count has not dropped below " <>
      "#{critical} for ~#{minutes} minutes. A proxy holds connections, so a spike " <>
      "is normal — one that never drains is a leak."
  end

  # Two reasons to write: this process raised and the condition ended, or this
  # is the first healthy tick after a boot and a previous run may have left a
  # row behind. Every other healthy tick is free.
  defp clear_notification(state) do
    cond do
      not notifications_enabled?() ->
        state

      Map.get(state, :notified?, false) ->
        # Same rule as the raise path: the guards here fire once per
        # transition, so remembering a clear that failed would mean no later
        # healthy tick ever retries it and the "not draining" notification
        # outlives the leak it describes.
        case SystemNotifications.resolve(@notification_ref) do
          :error ->
            state

          _cleared ->
            state
            |> Map.put(:notified?, false)
            |> Map.put(:last_message, nil)
            |> Map.put(:boot_reconciled?, true)
        end

      not Map.get(state, :boot_reconciled?, false) ->
        case SystemNotifications.resolve(@notification_ref) do
          :error -> state
          _cleared -> Map.put(state, :boot_reconciled?, true)
        end

      true ->
        state
    end
  end

  defp log_port_sample do
    sample =
      Port.list()
      |> Enum.take(10)
      |> Enum.map_join("\n", fn port ->
        # A port can close between Port.list/0 and Port.info/1, which then
        # returns nil.
        info = Port.info(port) || []
        name = Keyword.get(info, :name, "unknown")
        connected = Keyword.get(info, :connected, nil)
        "  #{inspect(port)} - #{name} (connected: #{inspect(connected)})"
      end)

    Logger.error("[SocketMonitor] Sample ports:\n#{sample}")
  end
end
