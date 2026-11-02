defmodule AlterneraProxy.SettingsCacheOutageTest do
  @moduledoc """
  A tenant-settings load that fails (the database is away) keeps the cache
  as it is: the entries stay served until a load succeeds. A load that
  succeeds with no tenants is not that case and clears the table, since
  the tenants are gone.

  Before 2026-11-02 a failed read came back as an empty tenant map and
  the refresh deleted every cached tenant as stale, so an outage emptied
  the cache at its first refresh and every reader fell back to defaults.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SettingsCache

  @tenant "tenant-outage"

  setup do
    unique = System.unique_integer([:positive])

    {:ok, outcome} =
      Agent.start_link(fn -> {:ok, %{@tenant => %{recording_mode: :record_all}}} end)

    pid =
      start_supervised!(
        {SettingsCache,
         name: :"settings_cache_outage_#{unique}",
         table_name: :"settings_cache_outage_table_#{unique}",
         certificate_lookup: false,
         loader: fn _certificate_lookup -> Agent.get(outcome, & &1) end}
      )

    %{pid: pid, table: :sys.get_state(pid).table, outcome: outcome}
  end

  defp refresh(pid) do
    send(pid, :scheduled_refresh)
    :sys.get_state(pid)
  end

  defp cached(table), do: :ets.lookup(table, {:settings, @tenant})

  test "a failed load keeps the cached tenants", %{pid: pid, table: table, outcome: outcome} do
    assert [{_key, %{recording_mode: :record_all}}] = cached(table)

    Agent.update(outcome, fn _ -> {:error, %DBConnection.ConnectionError{message: "away"}} end)
    refresh(pid)

    assert [{_key, %{recording_mode: :record_all}}] = cached(table)
  end

  test "a load that raises keeps the cached tenants", %{pid: pid, table: table, outcome: outcome} do
    # Neither `{:ok, _}` nor `{:error, _}`: the cache's match on the
    # loader's result raises, and its rescue keeps the cache.
    Agent.update(outcome, fn _ -> :raise end)
    refresh(pid)

    assert [{_key, %{recording_mode: :record_all}}] = cached(table)
  end

  test "a load with no tenants clears the cache", %{pid: pid, table: table, outcome: outcome} do
    Agent.update(outcome, fn _ -> {:ok, %{}} end)
    refresh(pid)

    assert cached(table) == []
  end

  test "the cache recovers at the next successful load",
       %{pid: pid, table: table, outcome: outcome} do
    Agent.update(outcome, fn _ -> {:error, :away} end)
    refresh(pid)
    assert [_entry] = cached(table)

    Agent.update(outcome, fn _ -> {:ok, %{@tenant => %{recording_mode: :record_selected}}} end)
    refresh(pid)

    assert [{_key, %{recording_mode: :record_selected}}] = cached(table)
  end
end
