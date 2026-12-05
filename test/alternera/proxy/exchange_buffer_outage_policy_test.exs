defmodule Alternera.Proxy.ExchangeBufferOutagePolicyTest do
  @moduledoc """
  A tenant's `database_outage_policy`, from the row through the settings
  cache to the exchange buffer's watermark: above high water while the
  database is away, a `:hold` tenant's producer is held, a `:pass`
  tenant's is shed, and a `:refuse` tenant is refused at the door
  (`ExchangeBuffer.refusing?/1`) and shed.
  """
  # async: false — the outage flag, the shed table, a named flusher and
  # the marks in the application environment, all global.
  use Alternera.DataCase, async: false

  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.SettingsCache

  @table :exchange_buffer

  setup do
    previous = Application.get_env(:alternera, :exchange_buffer, [])

    Application.put_env(
      :alternera,
      :exchange_buffer,
      Keyword.merge(previous, high_water_rows: 3, low_water_rows: 1)
    )

    # No other buffer's flush may set or clear the flag under these tests;
    # the test starts its own ExchangeBuffer below.
    Alternera.RecordingBuffers.suspend([ExchangeBuffer])

    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(:recording_outage_shed)
    RecordingOutage.database_up()

    on_exit(fn ->
      Application.put_env(:alternera, :exchange_buffer, previous)
      :ets.delete_all_objects(@table)
      :ets.delete_all_objects(:recording_outage_shed)
      RecordingOutage.database_up()
    end)

    pid = start_supervised!({ExchangeBuffer, flush_interval: 60_000})
    await_first_pass(pid)

    # Rows the drain leaves in place: fillers are no buffered exchanges.
    for _ <- 1..4, do: :ets.insert(@table, {{:filler, make_ref()}, :filler})

    tenant = Alternera.TestHelpers.create_tenant()
    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    %{tenant: tenant}
  end

  defp set_policy(tenant, policy) do
    tenant =
      tenant
      |> Ash.Changeset.for_update(:update_recording, %{database_outage_policy: policy},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    :ok = SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  test "the default holds, and refuses nobody", %{tenant: tenant} do
    RecordingOutage.database_down(%RuntimeError{message: "away"})

    refute ExchangeBuffer.refusing?(tenant.id)
    producer = Task.async(fn -> ExchangeBuffer.hold_producer(tenant.id) end)
    refute Task.yield(producer, 150), "a hold tenant's producer was not held"
    Task.shutdown(producer, :brutal_kill)
  end

  test "pass sheds the producer and refuses nobody", %{tenant: tenant} do
    set_policy(tenant, :pass)
    RecordingOutage.database_down(%RuntimeError{message: "away"})

    refute ExchangeBuffer.refusing?(tenant.id)
    assert ExchangeBuffer.hold_producer(tenant.id) == :shed
    assert RecordingOutage.shed_counts() == %{{tenant.id, :exchanges} => 1}
  end

  test "refuse refuses at the door and sheds what is in flight", %{tenant: tenant} do
    set_policy(tenant, :refuse)

    # Reachable database: nothing of the policy applies.
    refute ExchangeBuffer.refusing?(tenant.id)

    RecordingOutage.database_down(%RuntimeError{message: "away"})
    assert ExchangeBuffer.refusing?(tenant.id)
    refute ExchangeBuffer.refusing?(nil)
    assert ExchangeBuffer.hold_producer(tenant.id) == :shed

    # Below the marks nothing is refused, whatever the policy.
    :ets.delete_all_objects(@table)
    refute ExchangeBuffer.refusing?(tenant.id)
    assert ExchangeBuffer.hold_producer(tenant.id) == :ok
  end

  defp await_first_pass(pid, turns \\ 200) do
    case Process.read_timer(:sys.get_state(pid).flush_timer) do
      left when is_integer(left) and left > 10_000 ->
        :ok

      _not_yet when turns > 0 ->
        Process.sleep(10)
        await_first_pass(pid, turns - 1)

      _not_yet ->
        flunk("the flusher's first pass did not run")
    end
  end
end
