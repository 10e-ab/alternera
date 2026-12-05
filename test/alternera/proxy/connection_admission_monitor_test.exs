defmodule Alternera.Proxy.ConnectionAdmissionMonitorTest do
  @moduledoc """
  Regression tests for how ConnectionAdmission holds and gives up its monitors.
  The first was the leak where `transfer_to_handler/2` monitored the handler
  but never demonitored the original caller (the long-lived AcceptWorker),
  leaking one monitor per connection.

  Runs against the singleton (its `init/1` creates named ETS tables, so a second
  isolated instance can't be started). Assertions use membership of the specific
  pids/tokens this test creates, so concurrent admissions don't interfere.
  """
  # async: false — several tests suspend the singleton server (`:sys.suspend/1`),
  # which would stall every other test's admissions, and read its node-wide
  # pending-handshake count.
  use ExUnit.Case, async: false

  alias Alternera.Proxy.ConnectionAdmission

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

  # A request the server reaches after its caller gave up used to be admitted
  # anyway, for a caller that would never hand the token on. The AcceptWorker
  # never dies, so its monitor never fired either: each such token stayed taken
  # until a restart, and the pool shrank one burst at a time.
  test "a request the server reaches after the caller's timeout is not admitted" do
    # This test's own call waits 300 ms instead of the 1 s every connection
    # waits; the server's deadline is still the call's less its margin.
    Alternera.ScopedEnv.put_test_override(:connection_admission_timeout_ms, 300)
    server = Process.whereis(ConnectionAdmission)
    before = sync().pending_handshakes

    :ok = :sys.suspend(server)

    try do
      assert {:error, :overloaded} = ConnectionAdmission.request_admission("10.9.8.7")
    after
      :ok = :sys.resume(server)
    end

    assert sync().pending_handshakes == before
    refute self() in monitored_pids()
  end

  # The margin is a tenth of a wait shorter than a second: a fixed 100 ms
  # put a 50 ms wait's deadline in the past, and every request was refused.
  test "a wait shorter than the margin still admits a request the server reaches" do
    Alternera.ScopedEnv.put_test_override(:connection_admission_timeout_ms, 50)
    before = sync().pending_handshakes

    assert {:ok, token} = ConnectionAdmission.request_admission("10.9.8.6")
    ConnectionAdmission.release_handshake(token)

    assert sync().pending_handshakes == before
  end

  # The per-IP count was incremented first and the pid recorded afterwards by
  # a call to this server; when that call timed out the record was skipped,
  # and with no record neither release path could give the count back.
  test "an IP slot claimed while the server is slow is still given back" do
    server = Process.whereis(ConnectionAdmission)
    ip = "10.#{:rand.uniform(200)}.#{:rand.uniform(200)}.#{:rand.uniform(200)}"
    holder = spawn(fn -> Process.sleep(:infinity) end)

    :ok = :sys.suspend(server)

    try do
      {micros, result} =
        :timer.tc(fn -> ConnectionAdmission.request_admission_for_ip(ip, holder) end)

      assert result == :ok
      assert micros < 1_000_000
      assert ConnectionAdmission.get_ip_connection_count(ip) == 1

      ConnectionAdmission.release_ip_slot(ip, holder)
      assert ConnectionAdmission.get_ip_connection_count(ip) == 0
    after
      :ok = :sys.resume(server)
    end

    sync()
    assert ConnectionAdmission.get_ip_connection_count(ip) == 0
    refute holder in monitored_pids()
    Process.exit(holder, :kill)
  end

  # Released and claimed again before the server ran the first claim's
  # monitor cast: both casts found a row and each wrote its ref, so the first
  # monitor was overwritten and held until the pid exited.
  test "a slot claimed again before its first monitor is set holds one monitor" do
    server = Process.whereis(ConnectionAdmission)
    ip = "10.#{:rand.uniform(200)}.#{:rand.uniform(200)}.#{:rand.uniform(200)}"
    holder = spawn(fn -> Process.sleep(:infinity) end)

    :ok = :sys.suspend(server)

    try do
      assert :ok = ConnectionAdmission.request_admission_for_ip(ip, holder)
      ConnectionAdmission.release_ip_slot(ip, holder)
      assert :ok = ConnectionAdmission.request_admission_for_ip(ip, holder)
    after
      :ok = :sys.resume(server)
    end

    sync()
    assert Enum.count(monitored_pids(), &(&1 == holder)) == 1

    ConnectionAdmission.release_ip_slot(ip, holder)
    sync()
    refute holder in monitored_pids()
    Process.exit(holder, :kill)
  end

  test "an IP slot whose holder dies is given back once the monitor is in place" do
    ip = "10.#{:rand.uniform(200)}.#{:rand.uniform(200)}.#{:rand.uniform(200)}"
    holder = spawn(fn -> Process.sleep(:infinity) end)

    assert :ok = ConnectionAdmission.request_admission_for_ip(ip, holder)
    sync()
    assert holder in monitored_pids()

    Process.exit(holder, :kill)
    wait_until(fn -> ConnectionAdmission.get_ip_connection_count(ip) == 0 end)
  end

  # The tenant quota's slots were registered the same way as the IP slots.
  test "a tenant slot claimed while the server is slow is still given back" do
    server = Process.whereis(ConnectionAdmission)
    tenant_id = Ecto.UUID.generate()
    holder = spawn(fn -> Process.sleep(:infinity) end)

    :ok = :sys.suspend(server)

    try do
      {micros, result} =
        :timer.tc(fn -> ConnectionAdmission.claim_tenant_slot(tenant_id, holder) end)

      assert result == :ok
      assert micros < 1_000_000
      assert ConnectionAdmission.get_tenant_connection_count(tenant_id) == 1
    after
      :ok = :sys.resume(server)
    end

    sync()
    assert holder in monitored_pids()

    Process.exit(holder, :kill)
    wait_until(fn -> ConnectionAdmission.get_tenant_connection_count(tenant_id) == 0 end)
  end
end
