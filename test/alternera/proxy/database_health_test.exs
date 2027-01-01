defmodule Alternera.Proxy.DatabaseHealthTest do
  @moduledoc """
  The health check's process against connections the test answers for. The
  rules are `DatabaseHealth.Verdict`'s, tested there.
  """
  # async: false — the node's health check and spool replaced by the test's, the
  # offline mode's snapshot, the vault's key and the outage flag, all global.
  use ExUnit.Case, async: false

  import Alternera.SpoolHelpers
  import Alternera.TestHelpers, only: [assert_eventually: 2]

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingSpool.Replayer

  @on %{enabled: true, spool_max_bytes: 1_073_741_824}
  @full {:error, %RuntimeError{message: "no space left on device"}}
  @gone {:error, %RuntimeError{message: "connection refused"}}

  setup do
    vault = Application.get_env(:alternera, Alternera.Vault)

    Application.put_env(:alternera, Alternera.Vault,
      ciphers: [default: {Cloak.Ciphers.AES.GCM, tag: "T", key: key(), iv_length: 12}]
    )

    Alternera.RecordingBuffers.suspend()
    # Another test, or a slow insert of one, may have left it set.
    RecordingOutage.database_up()
    :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, DatabaseHealth)
    replace_spool()

    on_exit(fn ->
      DatabaseOfflineMode.clear()
      Application.put_env(:alternera, Alternera.Vault, vault)
      {:ok, _pid} = Supervisor.restart_child(RecordingAndCleanupSupervisor, DatabaseHealth)
      RecordingOutage.database_up()
    end)

    answers = start_supervised!({Agent, fn -> {{:ok, %{rows: [[false]]}}, {:ok, %{}}} end})

    ask = fn sql, _params ->
      {probe, write} = Agent.get(answers, & &1)
      if sql =~ "pg_is_in_recovery", do: probe, else: write
    end

    start = fn ->
      start_supervised!({DatabaseHealth, interval: 5, connect: fn -> {:ok, ask} end, pool: ask})
    end

    %{
      answer: fn probe, write -> Agent.update(answers, fn _ -> {probe, write} end) end,
      start: start
    }
  end

  defp state_is(state),
    do: assert_eventually(fn -> assert DatabaseHealth.status().state == state end, timeout: 3_000)

  test "nothing is asked with the mode off, and the buffers' own inserts set the flag", context do
    context.answer.(@gone, @gone)
    context.start.()
    assert %{active: false, state: :online} = DatabaseHealth.status()
    DatabaseHealth.write_failed(%DBConnection.ConnectionError{message: "closed"})
    assert RecordingOutage.down?()
    refute DatabaseHealth.hold_writes?()
    DatabaseHealth.write_ok()
    refute RecordingOutage.down?()
  end

  test "offline holds the writes, and it is back after a trial", context do
    context.start.()
    DatabaseOfflineMode.put(@on)
    assert_eventually(fn -> assert DatabaseHealth.active?() end, timeout: 2_000)
    refute DatabaseHealth.hold_writes?()

    context.answer.(@gone, @gone)
    state_is(:offline)
    assert DatabaseHealth.hold_writes?()
    assert %{reason: "connection refused", since: %DateTime{}} = DatabaseHealth.status()

    # Answers, but its disk is full.
    context.answer.({:ok, %{rows: [[false]]}}, @full)
    state_is(:cannot_save)
    assert DatabaseHealth.hold_writes?()

    start_supervised!({Replayer, ready: &{:buffers, &1}})
    context.answer.({:ok, %{rows: [[false]]}}, {:ok, %{}})
    state_is(:online)
    refute RecordingOutage.down?()
  end

  test "failed recordings count, a busy pool does not", context do
    context.start.()
    DatabaseOfflineMode.put(@on)
    assert_eventually(fn -> assert DatabaseHealth.active?() end, timeout: 2_000)
    busy = %DBConnection.ConnectionError{message: "busy", reason: :queue_timeout}
    context.answer.({:ok, %{rows: [[false]]}}, @full)
    for _ <- 1..5, do: DatabaseHealth.write_failed(busy)
    :sys.get_state(DatabaseHealth)
    assert DatabaseHealth.up?()

    for _ <- 1..3, do: DatabaseHealth.write_failed(%RuntimeError{message: "disk full"})
    :sys.get_state(DatabaseHealth)
    assert DatabaseHealth.status().state == :cannot_save
  end

  test "turning the mode off in an outage lets the buffers try again", context do
    context.answer.(@gone, @gone)
    context.start.()
    DatabaseOfflineMode.put(@on)
    state_is(:offline)
    DatabaseOfflineMode.put(%{@on | enabled: false})
    assert_eventually(fn -> refute DatabaseHealth.hold_writes?() end, timeout: 2_000)
    assert RecordingOutage.down?()
  end
end
