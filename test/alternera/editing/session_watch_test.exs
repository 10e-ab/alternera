defmodule Alternera.Editing.SessionWatchTest do
  @moduledoc """
  `Editing.SessionWatch`: a participant hears that its session went down, in
  the envelope it routes the session's messages by, once per session and
  tag, and not for a `:normal` stop.
  """

  use ExUnit.Case, async: true

  alias Alternera.Editing.SessionWatch

  # A stand-in session: a process that waits to be told how to exit.
  defp session do
    spawn(fn ->
      receive do
        {:exit, reason} -> exit(reason)
      end
    end)
  end

  defp stop(pid, reason) do
    ref = Process.monitor(pid)
    send(pid, {:exit, reason})
    assert_receive {:DOWN, ^ref, :process, ^pid, ^reason}
  end

  # The watcher monitors before it registers: once registered, it is
  # watching.
  defp watched(pid, envelope) do
    :ok = SessionWatch.watch(pid, envelope)
    me = self()

    assert_eventually_registered(fn ->
      Registry.lookup(Alternera.Editing.SessionWatchRegistry, {me, pid, elem(envelope, 0)})
    end)
  end

  defp assert_eventually_registered(fun, tries \\ 100) do
    case fun.() do
      [_watcher] ->
        :ok

      [] when tries > 0 ->
        Process.sleep(2)
        assert_eventually_registered(fun, tries - 1)
    end
  end

  test "a session that crashes is told, with its pid and reason" do
    pid = session()
    watched(pid, {:editing, :key})

    stop(pid, :boom)
    assert_receive {:editing, :key, {:session_down, ^pid, :boom}}
  end

  test "a shutdown (its supervisor going down) is told too" do
    pid = session()
    watched(pid, {:review, "tenant"})

    stop(pid, :shutdown)
    assert_receive {:review, "tenant", {:session_down, ^pid, :shutdown}}
  end

  test "a normal stop is not told" do
    pid = session()
    watched(pid, {:editing, :key})

    stop(pid, :normal)
    refute_receive {:editing, :key, _message}, 50
  end

  test "a session already gone when watched is not told (its reason is unknown)" do
    pid = session()
    stop(pid, :boom)

    :ok = SessionWatch.watch(pid, {:editing, :key})
    refute_receive {:editing, :key, _message}, 50
  end

  test "watching the same session twice tells once; another tag is told apart" do
    pid = session()
    watched(pid, {:editing, :key})
    :ok = SessionWatch.watch(pid, {:editing, :key})
    watched(pid, {:editing_observed_down, :key})

    stop(pid, :boom)
    assert_receive {:editing, :key, {:session_down, ^pid, :boom}}
    assert_receive {:editing_observed_down, :key, {:session_down, ^pid, :boom}}
    refute_receive {:editing, :key, _message}, 50
  end

  test "the watcher ends with its participant" do
    pid = session()
    test = self()

    participant =
      spawn(fn ->
        :ok = SessionWatch.watch(pid, {:editing, :key})
        send(test, :watching)

        receive do
          :done -> :ok
        end
      end)

    assert_receive :watching

    assert_eventually_registered(fn ->
      Registry.lookup(Alternera.Editing.SessionWatchRegistry, {participant, pid, :editing})
    end)

    [{watcher, _value}] =
      Registry.lookup(Alternera.Editing.SessionWatchRegistry, {participant, pid, :editing})

    # The monitor is a signal, ordered only with this process's other signals to
    # the watcher. On a loaded machine the participant's exit, and the
    # watcher's after it, overtook it, and the monitor then answered
    # `:noproc`. `Process.info/2` is such a signal: once it has answered, the
    # monitor is in place.
    ref = Process.monitor(watcher)
    assert {:monitored_by, monitors} = Process.info(watcher, :monitored_by)
    assert self() in monitors

    send(participant, :done)
    assert_receive {:DOWN, ^ref, :process, ^watcher, :normal}

    stop(pid, :boom)
  end
end
