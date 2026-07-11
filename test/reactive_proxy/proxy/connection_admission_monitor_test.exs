defmodule ReactiveProxy.Proxy.ConnectionAdmissionMonitorTest do
  @moduledoc """
  Regression test for the monitor leak where `transfer_to_handler/2` monitored
  the handler but never demonitored the original caller (the long-lived
  AcceptWorker), leaking one monitor per connection.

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
