defmodule ReactiveProxy.Proxy.ConnectionAdmissionMonitorTest do
  @moduledoc """
  Regression tests for how ConnectionAdmission holds and gives up its monitors.
  The first was the leak where `transfer_to_handler/2` monitored the handler
  but never demonitored the original caller (the long-lived AcceptWorker),
  leaking one monitor per connection.

  Runs against the singleton (its `init/1` creates named ETS tables, so a second
  isolated instance can't be started). Assertions use membership of the specific
  pids/tokens this test creates, so concurrent admissions don't interfere.
  """
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.ConnectionAdmission

  setup do
    if Process.whereis(ConnectionAdmission) == nil do
      raise "ConnectionAdmission must be running for this test"
    end

    :ok
  end

  defp monitored_pids do
    {:monitors, mons} = Process.info(Process.whereis(ConnectionAdmission), :monitors)
    Enum.map(mons, fn {:process, p} -> p end)
  end

  defp sync, do: ConnectionAdmission.stats()

  test "transfer_to_handler demonitors the caller and monitors the handler instead" do
    handlers =
      for _ <- 1..20 do
        {:ok, token} = ConnectionAdmission.request_admission()
        handler = spawn(fn -> Process.sleep(:infinity) end)
        ConnectionAdmission.transfer_to_handler(token, handler)
        handler
      end

    # Flush the async transfer casts.
    sync()

    monitored = monitored_pids()

    # The still-alive caller (this test process) must NOT be monitored — the old
    # bug left 20 dangling monitors on it that were never released.
    refute self() in monitored

    # Each handler is now monitored in the caller's place.
    for handler <- handlers, do: assert(handler in monitored)

    # When handlers die, their monitors are released (no lingering refs).
    Enum.each(handlers, &Process.exit(&1, :kill))
    wait_until(fn -> Enum.all?(handlers, &(&1 not in monitored_pids())) end)
  end

  test "release_handshake demonitors the caller" do
    {:ok, token} = ConnectionAdmission.request_admission()
    # request_admission monitors the caller (this process).
    sync()
    assert self() in monitored_pids()

    ConnectionAdmission.release_handshake(token)
    sync()

    refute self() in monitored_pids()
  end

  # The slot monitors belong to the ConnectionAdmission process, and
  # `Process.demonitor/2` from any other process is a silent no-op. Release used
  # to call it from the connection handler, so a released slot kept its monitor
  # and still delivered a DOWN when the handler died.
  test "releasing an IP slot removes its monitor while the holder lives on" do
    holder = spawn(fn -> Process.sleep(:infinity) end)
    ip = "192.0.2.#{System.unique_integer([:positive]) |> rem(250)}"

    :ok = ConnectionAdmission.request_admission_for_ip(ip, holder)
    sync()
    assert holder in monitored_pids()
    assert :ets.lookup(:ip_connection_pid_index, holder) == [{holder, ip}]

    :ok = ConnectionAdmission.release_ip_slot(ip, holder)
    sync()
    refute holder in monitored_pids()
    assert :ets.lookup(:ip_connection_pid_index, holder) == []
    assert ConnectionAdmission.get_ip_connection_count(ip) == 0

    Process.exit(holder, :kill)
  end

  # The DOWN path finds the slot through the pid -> ip index. The scan it
  # replaced matched on the monitor ref; the index path has to keep that check,
  # or a pid's OTHER monitor firing would release the slot a second time.
  test "a dying holder releases each IP slot exactly once" do
    base = System.unique_integer([:positive]) |> rem(200)
    ip_a = "198.51.100.#{base}"
    ip_b = "198.51.100.#{base + 1}"
    holder = spawn(fn -> Process.sleep(:infinity) end)
    bystander = spawn(fn -> Process.sleep(:infinity) end)

    :ok = ConnectionAdmission.request_admission_for_ip(ip_a, holder)
    :ok = ConnectionAdmission.request_admission_for_ip(ip_b, holder)
    :ok = ConnectionAdmission.request_admission_for_ip(ip_a, bystander)
    assert ConnectionAdmission.get_ip_connection_count(ip_a) == 2

    Process.exit(holder, :kill)
    wait_until(fn -> :ets.lookup(:ip_connection_pid_index, holder) == [] end)
    sync()

    assert ConnectionAdmission.get_ip_connection_count(ip_a) == 1
    assert ConnectionAdmission.get_ip_connection_count(ip_b) == 0
    assert :ets.lookup(:ip_connection_pids, {ip_a, holder}) == []
    assert :ets.lookup(:ip_connection_pids, {ip_b, holder}) == []

    ConnectionAdmission.release_ip_slot(ip_a, bystander)
    Process.exit(bystander, :kill)
  end

  test "a handler that dies mid-handshake gives its token back" do
    before = ConnectionAdmission.stats().pending_handshakes

    handlers =
      for _ <- 1..5 do
        {:ok, token} = ConnectionAdmission.request_admission()
        handler = spawn(fn -> Process.sleep(:infinity) end)
        ConnectionAdmission.transfer_to_handler(token, handler)
        handler
      end

    assert ConnectionAdmission.stats().pending_handshakes == before + 5

    Enum.each(handlers, &Process.exit(&1, :kill))
    wait_until(fn -> ConnectionAdmission.stats().pending_handshakes == before end)
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(10)
        wait_until(fun, attempts - 1)
    end
  end
end
