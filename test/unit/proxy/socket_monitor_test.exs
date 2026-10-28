defmodule AlterneraProxy.Proxy.SocketMonitorTest do
  @moduledoc """
  Contract for the port monitor's operator notification
  (`specs/034-critical-system-event/contracts/system_notifications.md` §3).

  The monitor's own alarm logic — a sustained window, not an instantaneous
  count — is what makes this notification trustworthy, so the tests drive
  `handle_info(:check_ports, state)` through real windows rather than calling
  the notification path directly.

  Note the config gate: notifications are OFF in the test environment because
  the supervised monitor keeps ticking for the whole suite and its writes
  would come from a process the sandbox never checked out. Each test here
  turns the gate back on for itself.
  """
  use AlterneraProxy.DataCase, async: false

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.Proxy.SocketMonitor

  @ref "system:ports_not_draining"

  defp system, do: AlterneraProxy.SystemActor.new()

  # Active only. A recovered condition keeps its row as history, so "the
  # monitor is not currently alarming" means no UNRESOLVED row.
  defp notification do
    Notification
    |> Ash.Query.filter(is_nil(tenant_id) and reference_id == ^@ref and is_nil(resolved_at))
    |> Ash.read!(actor: system(), authorize?: false)
    |> List.first()
  end

  # The real port count is whatever the test VM happens to hold, so the
  # thresholds move instead: "critical" below the live count means every
  # sample is over it, "warning" above means every sample is normal.
  defp thresholds(:critical) do
    put_monitoring(socket_warning_threshold: 0, socket_critical_threshold: 0)
  end

  defp thresholds(:normal) do
    count = SocketMonitor.port_count()
    put_monitoring(socket_warning_threshold: count * 10, socket_critical_threshold: count * 10)
  end

  # Above the warning threshold but below critical: elevated, yet draining.
  defp thresholds(:elevated) do
    count = SocketMonitor.port_count()
    put_monitoring(socket_warning_threshold: 0, socket_critical_threshold: count * 10)
  end

  defp put_monitoring(overrides) do
    existing = Application.get_env(:alternera_proxy, :monitoring, [])
    Application.put_env(:alternera_proxy, :monitoring, Keyword.merge(existing, overrides))
  end

  # Feed n ticks through the handler, threading state as the GenServer would.
  defp tick(state, n \\ 1) do
    Enum.reduce(1..n, state, fn _, acc ->
      {:noreply, next} = SocketMonitor.handle_info(:check_ports, acc)
      next
    end)
  end

  defp sustained,
    do: Application.get_env(:alternera_proxy, :monitoring)[:socket_sustained_samples]

  setup do
    original = Application.get_env(:alternera_proxy, :monitoring, [])

    # The overrides below are global, and the SUPERVISED monitor keeps its own
    # 30-second timer running for the whole suite. With notifications on and
    # the critical threshold at 0, its next tick raises the same row and
    # broadcasts on the same topic these tests assert about — a tick landing
    # inside a 100 ms `refute_receive` window is a CI failure that reproduces
    # about once in three hundred runs. Suspend it while the gate is open; the
    # queued tick is handled on resume, after the thresholds are back.
    suspend_supervised_monitor()

    put_monitoring(
      socket_monitor_notifications: true,
      socket_sustained_samples: 3,
      socket_check_interval_ms: 30_000
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :monitoring, original)
      resume_supervised_monitor()
    end)

    :ok
  end

  defp suspend_supervised_monitor do
    case Process.whereis(SocketMonitor) do
      nil -> :ok
      pid -> :sys.suspend(pid)
    end
  end

  defp resume_supervised_monitor do
    case Process.whereis(SocketMonitor) do
      nil -> :ok
      pid -> :sys.resume(pid)
    end
  end

  describe "sustained critical" do
    test "raises an error notification once the window is full" do
      thresholds(:critical)

      before = SocketMonitor.port_count()
      state = tick(%{recent: []}, sustained())

      assert state.notified? == true

      notification = notification()
      assert notification.severity == :error
      assert notification.category == :system
      assert notification.tenant_id == nil
      assert notification.title =~ "Port"

      # The count is the VM's LIVE port total as the raising tick saw it, and
      # the rest of the suite opens and closes sockets while this test runs:
      # comparing it for equality with a second read failed 44 vs 45 in a full
      # run (2026-09-19). Bracket it with a read on either side instead.
      readings = [before, SocketMonitor.port_count()]
      count = notification.metadata["count"]
      assert is_integer(count)
      assert count >= Enum.min(readings) - 10
      assert count <= Enum.max(readings) + 10
    end

    test "does not raise before the window is full" do
      thresholds(:critical)

      tick(%{recent: []}, sustained() - 1)

      assert notification() == nil
    end

    # A steady leak used to rewrite the row and broadcast on every tick,
    # because the exact port count moves constantly and any message change
    # counts as a visible one. That re-rendered every super-admin banner every
    # 30 seconds during exactly the incident where the monitor should be
    # cheapest.
    test "an ongoing leak does not rewrite the notification on every tick" do
      thresholds(:critical)
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, SystemNotifications.topic())

      # A pinned count: the message buckets the count, and a VM whose real
      # count straddles a bucket boundary would rewrite the row legitimately.
      state = tick(%{recent: [], port_count_override: 1_234}, sustained())
      assert_receive {:notifications_updated, :installation}

      updated_at = notification().updated_at

      tick(state, 5)

      refute_receive {:notifications_updated, :installation}, 100
      assert notification().updated_at == updated_at
    end
  end

  describe "recovery" do
    test "clears the notification when the count returns to normal" do
      thresholds(:critical)
      state = tick(%{recent: []}, sustained())
      assert notification() != nil

      thresholds(:normal)
      state = tick(state)

      assert notification() == nil
      assert state.notified? == false
    end

    # The middle branch: one sample dipped under critical, so the window is no
    # longer all-critical even though the count is still high. The alarm says
    # the count "has not dropped below" the threshold — which just became
    # false — so it must not keep standing with stale numbers.
    test "clears once the count starts draining, even while still elevated" do
      thresholds(:critical)
      state = tick(%{recent: []}, sustained())
      assert notification() != nil

      thresholds(:elevated)
      state = tick(state)

      assert notification() == nil
      assert state.notified? == false
    end

    # A leak that ended while the node was down would otherwise leave a
    # notification nobody can clear — the producer is the only thing that
    # knows the condition is over.
    test "reconciles a row left behind by a previous run, once, at boot" do
      thresholds(:critical)
      tick(%{recent: []}, sustained())
      assert notification() != nil

      thresholds(:normal)
      fresh_state = tick(%{recent: []})

      assert notification() == nil
      assert fresh_state.boot_reconciled? == true
    end

    test "healthy ticks after the boot reconcile do not touch the database" do
      thresholds(:normal)
      state = tick(%{recent: []})
      assert state.boot_reconciled? == true

      # Nothing raised, nothing to clear: a healthy node runs this forever.
      state = tick(state, 5)
      assert Map.get(state, :notified?, false) == false
      assert notification() == nil
    end
  end

  describe "the notification gate" do
    test "no notification is written when disabled" do
      put_monitoring(socket_monitor_notifications: false)
      thresholds(:critical)

      tick(%{recent: []}, sustained())

      assert notification() == nil
    end
  end

  describe "a write that fails" do
    # The remembered message is what suppresses the next tick's write, so it
    # must describe what was WRITTEN, not what this tick meant to write.
    # Remembering the intent meant one failed write left a live leak
    # unreported until the count crossed into a new bucket or the node
    # restarted — and the other way out, a healthy tick, is precisely what a
    # leak never produces.
    test "is not remembered as raised" do
      unwritable_message()

      state = tick(%{recent: []}, sustained())

      assert notification() == nil, "the write was supposed to fail"

      # Read as production reads it: a failed raise leaves the state entirely
      # untouched, so the keys may not be there at all.
      refute Map.get(state, :notified?, false),
             "a notification that was never written must not be remembered"

      refute Map.get(state, :last_message),
             "caching this message would suppress every retry"
    end

    test "is retried, and lands once it can be written" do
      unwritable_message()
      state = tick(%{recent: []}, sustained())
      assert notification() == nil

      # Same leak, message now short enough to store: the earlier failures
      # left nothing behind that suppresses it.
      thresholds(:critical)
      state = tick(state)

      assert state.notified?
      assert notification().severity == :error
    end
  end

  # `leak_message/3` interpolates the configured critical threshold, and the
  # message column stops at 1000 characters. A threshold this far below the
  # live port count still reads as critical on every sample, so the monitor
  # takes its normal alarm path and fails on the write itself.
  defp unwritable_message do
    put_monitoring(
      socket_warning_threshold: 0,
      socket_critical_threshold: -Integer.pow(10, 1200)
    )
  end

  test "the sustained-window logic itself is unchanged" do
    thresholds(:critical)

    state = tick(%{recent: []}, sustained() + 2)

    # The window never grows past the configured sample count.
    assert length(state.recent) == sustained()
  end
end
