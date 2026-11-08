defmodule AlterneraProxy.SettingsCacheStaleTenantsTest do
  @moduledoc """
  A refresh drops every tenant the database no longer has, each with all of
  its per-key entries, in time linear in the tenants.

  Until 2026-11-08 each stale tenant's per-key entries went through a
  `match_delete` that scanned the whole table, so a refresh was quadratic:
  3,000 stale tenants of about a hundred keys took 20 s, past
  `refresh_sync/1`'s 15 s call timeout. The application's cache keeps every
  tenant a non-async test creates (the sandbox rolls the row back, the cache
  entry stays), so late in the suite `Testing.Review`'s tenant-wide ignore
  failed with `{:error, :settings_not_refreshed}`.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SettingsCache

  @kept "tenant-kept"
  @stale_count 3_000

  defp settings(n), do: Map.new(1..100, &{:"key_#{&1}", n})

  setup do
    unique = System.unique_integer([:positive])

    all =
      Map.new(1..@stale_count, &{"tenant-stale-#{&1}", settings(&1)})
      |> Map.put(@kept, settings(0))

    {:ok, outcome} = Agent.start_link(fn -> {:ok, all} end)

    pid =
      start_supervised!(
        {SettingsCache,
         name: :"settings_cache_stale_#{unique}",
         table_name: :"settings_cache_stale_table_#{unique}",
         certificate_lookup: false,
         loader: fn _certificate_lookup -> Agent.get(outcome, & &1) end}
      )

    %{pid: pid, table: :sys.get_state(pid).table, outcome: outcome}
  end

  test "thousands of stale tenants go in one quick refresh",
       %{pid: pid, table: table, outcome: outcome} do
    assert :ets.info(table, :size) > @stale_count * 100

    Agent.update(outcome, fn _ -> {:ok, %{@kept => settings(0)}} end)

    # The call `refresh_sync/1` makes, with a third of its timeout.
    assert :ok = GenServer.call(pid, :refresh, 5_000)

    tenants =
      table
      |> :ets.tab2list()
      |> Enum.flat_map(fn
        {{:settings, id}, _} -> [id]
        {{:setting, id, _key}, _} -> [id]
        {{:body_matching_enabled, id}, _} -> [id]
        _other -> []
      end)
      |> Enum.uniq()

    assert tenants == [@kept]
    assert :ets.lookup_element(table, {:setting, @kept, :key_1}, 2) == 0
  end
end
