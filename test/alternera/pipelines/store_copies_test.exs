defmodule Alternera.Pipelines.StoreCopiesTest do
  @moduledoc """
  A node's copies of persistent stores (`Store.Copies`): reads from memory, how
  a copy is kept right, its size, and what a store does while the database is
  away and when it is back.
  """
  # async: false — the offline mode, the health check and the copies are the
  # node's.
  use Alternera.DataCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.OutageHelpers
  import Alternera.TestHelpers
  import ExUnit.CaptureLog

  alias Alternera.DatabaseOfflineMode
  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Store.Copies
  alias Alternera.Pipelines.Store.Copies.Rows
  alias Alternera.Pipelines.Store.Copies.Sync
  alias Alternera.Pipelines.Store.Copies.Table
  alias Alternera.Pipelines.Store.Copies.WriteBack
  alias Alternera.Pipelines.Store.Limits
  alias Alternera.Pipelines.Store.Persistent
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Repo

  @ref {:named, "kept"}

  setup do
    features = Application.get_env(:alternera, :features, %{})
    Licensing.put_test_override(:features, Map.put(features, :persistent_store, true))
    tenant = create_tenant().id

    on_exit(fn ->
      for {key, _write, _state} <- Table.all_kept(), do: forget(key)
      Copies.reconcile([])
    end)

    %{tenant: tenant}
  end

  # The process owns the table: a claim that is settled with nothing to keep.
  defp forget(key) do
    with {:ok, _write} <- Copies.claim(key), do: Copies.settled(key, :other)
  end

  defp persistent(tenant, attrs \\ %{}) do
    {:ok, config} =
      StoreConfig.create(
        Map.merge(%{tenant_id: tenant, name: "kept", kind: :persistent}, attrs),
        authorize?: false,
        tenant: tenant
      )

    config
  end

  # With nothing else for the database to do. The process may be at it too.
  defp store_kept do
    assert_eventually(fn -> assert WriteBack.run(fn _load -> {nil, nil} end) == :ok end,
      timeout: 5_000
    )

    :ok
  end

  # What the process does by itself outside the tests.
  defp load(tenant) do
    {:ok, stores} = Rows.stores()
    :ok = Copies.reconcile(for {{^tenant, _name}, _settings} = store <- stores, do: store)
    :ok = Sync.run({tenant, "kept"})
  end

  defp put(tenant, key, value, opts \\ []),
    do: Store.put(tenant, @ref, key, value, [limits: limits()] ++ opts)

  defp increment(tenant, key, by \\ 1, opts \\ []) do
    Store.update(
      tenant,
      @ref,
      key,
      {:increment, by},
      [limits: limits(), create_if_missing: true] ++ opts
    )
  end

  defp limits(overrides \\ %{}), do: Limits.new(overrides)

  defp value(tenant, key) do
    case Store.get(tenant, @ref, key) do
      {:ok, value, _meta} -> value
      other -> other
    end
  end

  # As another node, or a hand, writes the row.
  defp behind(tenant, key, value, written_at \\ DateTime.utc_now()) do
    Repo.query!(
      "INSERT INTO pipeline_store_entries (tenant_id, environment_id, store, key, readable_key, " <>
        "value, value_bytes, written_at, version) VALUES ($1, $2, 'kept', $3, $3, $4, 10, $5, " <>
        "nextval('pipeline_store_entry_versions')) ON CONFLICT (tenant_id, environment_id, store, key) " <>
        "DO UPDATE SET value = EXCLUDED.value, written_at = EXCLUDED.written_at, " <>
        "version = EXCLUDED.version",
      [
        Ecto.UUID.dump!(tenant),
        Ecto.UUID.dump!("00000000-0000-0000-0000-000000000000"),
        key,
        :erlang.term_to_binary(value),
        written_at
      ]
    )
  end

  defp in_database(tenant, key) do
    case Rows.entries({tenant, "kept"}, [{tenant, key}]) do
      {:ok, [{_key, entry}]} -> entry.value
      {:ok, []} -> :miss
    end
  end

  defp status(tenant), do: Copies.status(tenant, "kept")

  describe "reads from memory" do
    test "ask nothing of the database, and see what this node writes", %{tenant: tenant} do
      persistent(tenant)
      put(tenant, "k", 1)
      put(tenant, "other", "x", ttl: 3600)
      load(tenant)
      assert %{state: :ready, trusted?: true, entries: 2} = status(tenant)

      behind(tenant, "k", 2)
      assert value(tenant, "k") == 1
      assert value(tenant, "none") == :miss

      :ok = put(tenant, "k", 3)
      assert value(tenant, "k") == 3
      assert {:ok, 4, _} = increment(tenant, "k")
      assert value(tenant, "k") == 4
      assert {:ok, 1, %{created: true}} = increment(tenant, "new")
      assert value(tenant, "new") == 1

      assert {:ok, entries, %{truncated: false}} = Store.entries(tenant, @ref, prefix: "")

      assert Enum.sort(for(e <- entries, do: {e.key, e.value})) == [
               {"k", 4},
               {"new", 1},
               {"other", "x"}
             ]

      assert {:ok, true} = Store.delete(tenant, @ref, "k")
      assert value(tenant, "k") == :miss
      assert {:ok, 300_000} = Store.lifetime_ms(tenant, @ref, "new")
    end

    test "an entry ends by the clock", %{tenant: tenant} do
      persistent(tenant)
      load(tenant)
      :ok = Store.put(tenant, @ref, "k", 1, limits: limits(%{ttl_ms: 40}))
      assert value(tenant, "k") == 1
      Process.sleep(50)
      assert value(tenant, "k") == :miss
    end

    test "each environment has its own entries", %{tenant: tenant} do
      persistent(tenant)
      env = Store.Scope.environment(tenant, Ecto.UUID.generate())
      put(tenant, "k", "default")
      put(env, "k", "other")
      load(tenant)
      assert %{entries: 2} = status(tenant)
      assert value(tenant, "k") == "default"
      assert value(env, "k") == "other"
      assert {:ok, [%{value: "other"}], _} = Store.entries(env, @ref, prefix: "")
    end

    test "a store that is read from the database and refuses has no copy", %{tenant: tenant} do
      persistent(tenant, %{reads: :database, during_outage: :refuse, read_cache_ms: 0})
      put(tenant, "k", 1)
      load(tenant)
      assert %{state: :none, entries: 0} = status(tenant)
      behind(tenant, "k", 2)
      assert value(tenant, "k") == 2
    end

    test "clearing the store empties the copy", %{tenant: tenant} do
      persistent(tenant)
      put(tenant, "k", 1)
      load(tenant)
      assert {:ok, 1} = Store.clear(tenant, @ref)
      assert value(tenant, "k") == :miss
      load(tenant)
      assert %{trusted?: true, entries: 0} = status(tenant)
    end

    test "what replaces, evicts and refuses in a full store is in the copy too", %{tenant: tenant} do
      persistent(tenant, %{when_full: :evict})
      load(tenant)
      full = limits(%{max_entries: 2})
      for n <- 1..3, do: :ok = Store.put(tenant, @ref, "k#{n}", n, limits: full)
      held = %{entries: count} = status(tenant)
      assert {:ok, %{entries: ^count}} = Rows.summary({tenant, "kept"})
      assert held.trusted?
      assert value(tenant, "k3") == 3
    end
  end

  describe "a copy is kept right" do
    setup %{tenant: tenant} do
      persistent(tenant)
      put(tenant, "a", 1)
      put(tenant, "b", 1)
      load(tenant)
      :ok
    end

    test "the comparison finds what was missed", %{tenant: tenant} do
      behind(tenant, "a", 2)
      behind(tenant, "c", 3)

      Repo.query!("DELETE FROM pipeline_store_entries WHERE key = 'b' AND tenant_id = $1", [
        Ecto.UUID.dump!(tenant)
      ])

      :ok = Sync.run({tenant, "kept"})
      assert for(k <- ~w(a b c), do: value(tenant, k)) == [2, :miss, 3]
    end

    test "a row of a version that gives no number is found by its time", %{tenant: tenant} do
      Repo.query!(
        "UPDATE pipeline_store_entries SET value = $1, written_at = now() + interval '5 s' " <>
          "WHERE key = 'a' AND tenant_id = $2",
        [:erlang.term_to_binary(9), Ecto.UUID.dump!(tenant)]
      )

      :ok = Sync.run({tenant, "kept"})
      assert value(tenant, "a") == 9
    end

    test "another node's writes arrive in any order, and a number left out is noticed",
         %{tenant: tenant} do
      entry = %{
        version: {1_000_000_000, 0, nil},
        readable: "a",
        value: "newer",
        bytes: 10,
        written_ms: System.os_time(:millisecond),
        expires_ms: nil
      }

      store = {tenant, "kept"}
      key = {tenant, "a"}
      hear(1, {:wrote, store, key, entry})
      hear(2, {:wrote, store, key, %{entry | version: {1, 0, nil}, value: "older"}})
      assert value(tenant, "a") == "newer"
      hear(3, {:removed, store, [{key, {1_000_000_001, 0, nil}}]})
      assert value(tenant, "a") == :miss
      assert status(tenant).trusted?

      hear(5, {:wrote, store, {tenant, "b"}, %{entry | value: "b"}})
      refute status(tenant).trusted?
      assert value(tenant, "a") == 1
    end

    test "a delete has the number of what it deleted", %{tenant: tenant} do
      held = Table.version(table(tenant), {tenant, "a"})
      assert {:ok, true} = Store.delete(tenant, @ref, "a")
      assert Table.entry(table(tenant), {tenant, "a"}) == {:gone, held}
      :ok = put(tenant, "a", 2)
      assert value(tenant, "a") == 2
    end

    test "what changes while it is compared is not missed", %{tenant: tenant} do
      generation = status_generation(tenant)
      # A clear comes after the database was asked.
      assert {:ok, 2} = Store.clear(tenant, @ref)
      :ok = Copies.finished({tenant, "kept"}, generation, :same)
      refute status(tenant).trusted?
    end

    @tag :capture_log
    test "a value that cannot be read is an error, not a miss", %{tenant: tenant} do
      # The external form of an atom that this node does not know.
      unknown = <<131, 119, 20, "never_seen_atom_zzzz">>

      Repo.query!(
        "UPDATE pipeline_store_entries SET value = $1, version = 999999999 " <>
          "WHERE key = 'a' AND tenant_id = $2",
        [unknown, Ecto.UUID.dump!(tenant)]
      )

      :ok = Sync.run({tenant, "kept"})
      assert status(tenant).trusted?
      assert value(tenant, "a") == {:error, :store_unavailable}
      assert {:ok, [%{key: "b"}], _} = Store.entries(tenant, @ref, prefix: "")
    end

    defp status_generation(tenant), do: Table.copy({tenant, "kept"}).generation

    test "a write during the comparison is not undone by it", %{tenant: tenant} do
      {_table, generation} = Copies.begin({tenant, "kept"}, settings(tenant))
      listed = Table.version(table(tenant), {tenant, "a"})
      {:ok, [{key, old}]} = Rows.entries({tenant, "kept"}, [{tenant, "a"}])
      :ok = put(tenant, "a", "later")
      :ok = Copies.take({tenant, "kept"}, generation, [{key, old, listed}], [{key, listed}])
      assert value(tenant, "a") == "later"
    end

    defp hear(number, message) do
      send(Process.whereis(Copies), {:store_copies, :peer@nowhere, 1, number, message})
      :sys.get_state(Copies)
    end

    defp table(tenant), do: Table.copy({tenant, "kept"}).table
    defp settings(tenant), do: Table.copy({tenant, "kept"}).settings
  end

  describe "a store that is too large" do
    setup do
      before = Application.get_env(:alternera, Copies)
      Application.put_env(:alternera, Copies, before ++ [max_entries: 2])
      on_exit(fn -> Application.put_env(:alternera, Copies, before) end)
      raise_module_level(Copies, :error)
    end

    test "is read from the database, says so, and has a copy again when it fits",
         %{tenant: tenant} do
      persistent(tenant)
      for k <- ~w(a b), do: put(tenant, k, 1)
      load(tenant)
      assert %{state: :ready} = status(tenant)

      put(tenant, "c", 1)
      assert %{state: :too_large, entries: 0, why: why} = status(tenant)
      assert why =~ "3 entries"
      behind(tenant, "a", 2)
      assert value(tenant, "a") == 2

      :ok = Sync.run({tenant, "kept"})
      reference = "pipeline_store_too_large:#{tenant}:kept"

      assert %{title: title, link: link} =
               SystemNotifications.fetch_active(reference, tenant_id: tenant)

      assert title =~ "too large"
      assert link =~ "tenant_id=#{tenant}"

      {:ok, true} = Store.delete(tenant, @ref, "c")
      :ok = Sync.run({tenant, "kept"})
      assert %{state: :ready, trusted?: true, why: nil} = status(tenant)
      assert SystemNotifications.fetch_active(reference, tenant_id: tenant) == nil
    end

    test "cannot be given a setting that needs a copy, and keeps its others", %{tenant: tenant} do
      config = persistent(tenant, %{reads: :database, during_outage: :refuse})
      for k <- ~w(a b c), do: put(tenant, k, 1)
      opts = [authorize?: false, tenant: tenant]

      for attrs <- [%{reads: :memory}, %{during_outage: :read_only}] do
        assert {:error, error} = StoreConfig.update(config, attrs, opts)
        assert Exception.message(error) =~ "needs the whole store in memory: it has 3 entries"
      end

      assert {:ok, _} = StoreConfig.update(config, %{max_entries: 50}, opts)
      {:ok, true} = Store.delete(tenant, @ref, "c")
      assert {:ok, _} = StoreConfig.update(config, %{reads: :memory}, opts)
    end
  end

  describe "while the database is away" do
    setup do
      for module <- [SignInCopy, SignInCopy.Loader, Persistent, Copies, WriteBack],
          do: raise_module_level(module, :critical)

      answers = start_health_check()
      turn_on()
      %{answers: answers}
    end

    defp away(ctx) do
      go_offline(ctx)
      :ok = Copies.away(true)
    end

    defp back(ctx) do
      come_back(ctx)
      # What the check then waits for needs a database of its own.
      DatabaseOfflineMode.put(DatabaseOfflineMode.defaults())
      assert_eventually(fn -> refute DatabaseHealth.active?() end, timeout: 3_000)
      RecordingOutage.database_up()
      :ok = Copies.away(false)
    end

    test "a store that refuses answers neither", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :refuse})
      put(tenant, "k", 1)
      load(tenant)
      away(ctx)
      assert value(tenant, "k") == {:error, :store_unavailable}
      assert put(tenant, "k", 2) == {:error, :store_unavailable}
    end

    test "a read-only store is read, and its writes fail", %{tenant: tenant} = ctx do
      persistent(tenant, %{reads: :database, read_cache_ms: 0})
      put(tenant, "k", 1)
      load(tenant)
      behind(tenant, "k", 2)
      assert value(tenant, "k") == 2
      away(ctx)
      assert value(tenant, "k") == 1
      assert {:ok, [%{key: "k", value: 1}], _} = Store.entries(tenant, @ref, prefix: "")
      assert %{keys: [%{key: "k"}]} = Store.list_keys(tenant, @ref)
      assert %{entries: 1} = Store.stats(tenant, @ref)

      unavailable = {:error, :store_unavailable}
      assert put(tenant, "k", 2) == unavailable
      assert put(tenant, "n", 2, if_absent: true) == unavailable
      assert increment(tenant, "k") == unavailable
      assert Store.delete(tenant, @ref, "k") == unavailable
      assert Table.kept_count() == 0

      back(ctx)
      assert value(tenant, "k") == 2
    end

    test "a store that takes writes stores them when the database is back",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      for {k, v} <- [a: 1, b: 1, count: 10, gone: 1], do: put(tenant, to_string(k), v)
      load(tenant)
      away(ctx)

      :ok = put(tenant, "a", "outage")
      assert put(tenant, "a", 1, if_absent: true) == {:error, :store_key_exists}
      assert {:ok, true} = Store.delete(tenant, @ref, "gone")
      assert {:ok, false} = Store.delete(tenant, @ref, "gone")
      assert {:ok, 11, %{created: false}} = increment(tenant, "count")
      assert {:ok, 13, _} = increment(tenant, "count", 2)
      assert {:ok, 6, %{created: true}} = increment(tenant, "new", 1, initial: 5)
      assert for(k <- ~w(a b count gone new), do: value(tenant, k)) == ["outage", 1, 13, :miss, 6]
      assert in_database(tenant, "a") == 1
      assert Table.kept_count() == 4

      # Other nodes, which stored theirs first.
      behind(tenant, "count", 30)

      back(ctx)
      assert store_kept() == :ok
      assert Table.kept_count() == 0

      assert for(k <- ~w(a b count gone new), do: in_database(tenant, k)) ==
               ["outage", 1, 33, :miss, 6]

      :ok = Sync.run({tenant, "kept"})
      assert status(tenant).trusted?
      assert for(k <- ~w(a b count gone new), do: value(tenant, k)) == ["outage", 1, 33, :miss, 6]
    end

    test "a clear and a delete by prefix after it drop what is kept", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      load(tenant)
      away(ctx)
      for k <- ~w(s:1 s:2 t:1), do: put(tenant, k, 1)
      back(ctx)

      assert {:ok, _count} = Store.delete_prefix(tenant, @ref, "s:")
      assert Table.kept_count() == 1
      assert store_kept() == :ok
      assert for(k <- ~w(s:1 s:2 t:1), do: in_database(tenant, k)) == [:miss, :miss, 1]
    end

    test "a write that ended in the outage still replaces an entry from before the numbers",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", "old")

      # As the migration leaves it.
      Repo.query!("UPDATE pipeline_store_entries SET version = DEFAULT WHERE tenant_id = $1", [
        Ecto.UUID.dump!(tenant)
      ])

      load(tenant)
      away(ctx)
      :ok = Store.put(tenant, @ref, "k", "new", limits: limits(%{ttl_ms: 20}))
      Process.sleep(30)

      # The tables are the process's.
      :sys.replace_state(Copies, fn state ->
        store = {tenant, "kept"}
        :ok = Table.sweep(store, Table.copy(store).table, true)
        state
      end)

      back(ctx)
      assert store_kept() == :ok
      # Ended by now, though not for the test's transaction, whose clock stands still.
      assert in_database(tenant, "k") == "new"
    end

    test "what another node wrote before this one knew of the outage is there",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", "old")
      load(tenant)
      {number, _time, _origin} = Table.version(Table.copy({tenant, "kept"}).table, {tenant, "k"})
      now = System.os_time(:microsecond)

      entry = %{
        version: {number, now, :set},
        readable: "k",
        value: "theirs",
        bytes: 10,
        written_ms: div(now, 1000),
        expires_ms: nil
      }

      message = {:outage, {tenant, "kept"}, {tenant, "k"}, {:set, entry}}
      send(Process.whereis(Copies), {:store_copies, :early@nowhere, 1, 1, message})
      assert value(tenant, "k") == "old"
      away(ctx)
      assert value(tenant, "k") == "theirs"
    end

    test "the process stores what is kept as soon as the database is back",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      load(tenant)
      away(ctx)
      put(tenant, "k", 1)
      back(ctx)

      # It has done so, is at it, or waits a little for a busy database.
      %{job: job, queue: queue, waits_until: until} = :sys.get_state(Copies)
      wait = until - System.monotonic_time(:millisecond)

      assert Table.kept_count() == 0 or match?({_task, :write_back}, job) or
               :write_back in queue or wait in -5_000..60_000,
             inspect({job, queue, wait})
    end

    test "the later write wins, and the lifetimes are right, in a server of any time zone",
         %{tenant: tenant} = ctx do
      Repo.query!("SET LOCAL TIME ZONE 'Asia/Tokyo'")
      persistent(tenant, %{during_outage: :read_write})
      :ok = Store.put(tenant, @ref, "k", "before", limits: limits(%{ttl_ms: 60_000}))
      load(tenant)
      assert {:ok, left} = Store.lifetime_ms(tenant, @ref, "k")
      assert left in 50_000..60_000
      away(ctx)
      assert value(tenant, "k") == "before"
      assert {:ok, left} = Store.lifetime_ms(tenant, @ref, "k")
      assert left in 50_000..60_000
      :ok = Store.put(tenant, @ref, "k", "outage", limits: limits(%{ttl_ms: 60_000}))
      back(ctx)
      assert store_kept() == :ok
      assert in_database(tenant, "k") == "outage"
      :ok = Sync.run({tenant, "kept"})
      assert {:ok, left} = Store.lifetime_ms(tenant, @ref, "k")
      assert left in 50_000..60_000
    end

    test "of two writes the later wins", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      for k <- ~w(a b c), do: put(tenant, k, 1)
      load(tenant)
      away(ctx)
      :ok = put(tenant, "a", "here")
      :ok = put(tenant, "b", "here")
      {:ok, true} = Store.delete(tenant, @ref, "c")
      behind(tenant, "a", "there, later", DateTime.add(DateTime.utc_now(), 60))
      behind(tenant, "b", "there, earlier", DateTime.add(DateTime.utc_now(), -60))
      behind(tenant, "c", "there, later", DateTime.add(DateTime.utc_now(), 60))
      back(ctx)
      assert store_kept() == :ok

      assert for(k <- ~w(a b c), do: in_database(tenant, k)) == [
               "there, later",
               "here",
               "there, later"
             ]
    end

    test "a delete keeps an older write of another node from coming back",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", 1)
      load(tenant)
      away(ctx)
      :ok = put(tenant, "k", "older")
      {older, :waiting} = Table.kept({{tenant, "kept"}, {tenant, "k"}})
      Process.sleep(5)
      {:ok, true} = Store.delete(tenant, @ref, "k")
      back(ctx)
      assert store_kept() == :ok
      {:ok, _swept} = Persistent.sweep_expired()
      assert {:ok, :newer} = Rows.store({tenant, "kept"}, {tenant, "k"}, older)
      assert in_database(tenant, "k") == :miss
      assert :ok = put(tenant, "k", "new", if_absent: true)
    end

    test "an increment after a write or a delete goes on from that", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      for k <- ~w(a b), do: put(tenant, k, 100)
      load(tenant)
      away(ctx)
      {:ok, true} = Store.delete(tenant, @ref, "a")
      {:ok, 1, _} = increment(tenant, "a")
      :ok = put(tenant, "b", 5)
      {:ok, 6, _} = increment(tenant, "b")
      back(ctx)
      assert store_kept() == :ok
      assert for(k <- ~w(a b), do: in_database(tenant, k)) == [1, 6]
    end

    test "an operation on a key whose write waits stores that first", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "count", 10)
      load(tenant)
      away(ctx)
      {:ok, 11, _} = increment(tenant, "count")
      :ok = put(tenant, "other", 1)
      back(ctx)

      # The spool and the load have the write-back wait.
      assert WriteBack.run(fn _load -> {:processor, nil} end) == {:wait, 1_000}
      assert Table.kept_count() == 2
      :ok = Sync.run({tenant, "kept"})
      refute status(tenant).trusted?
      assert {:ok, [_, _], _} = Store.entries(tenant, @ref, prefix: "")

      assert {:ok, 12, _} = increment(tenant, "count")
      assert in_database(tenant, "count") == 12
      assert value(tenant, "other") == 1
      assert Table.kept_count() == 0
    end

    test "nodes without the database tell each other", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      for {k, v} <- [count: 10, a: 1], do: put(tenant, to_string(k), v)
      load(tenant)
      away(ctx)
      {:ok, 11, _} = increment(tenant, "count")
      :ok = put(tenant, "a", "here")
      store = {tenant, "kept"}
      count = Table.entry(Table.copy(store).table, {tenant, "count"})
      a = Table.entry(Table.copy(store).table, {tenant, "a"})
      {number, time, _origin} = a.version

      hear_all([
        {:outage, store, {tenant, "count"}, {:added, 5, %{count | value: 15}}},
        {:outage, store, {tenant, "a"},
         {:set,
          %{
            a
            | value: "there",
              written_ms: a.written_ms + 10,
              version: {number, time + 1, :set}
          }}}
      ])

      assert value(tenant, "count") == 16
      assert value(tenant, "a") == "there"
      # Only this node's own increment, and no longer its write of `a`.
      assert [{{_store, {_tenant, "count"}}, {:add, %{by: 1}}, :waiting}] = Table.all_kept()
    end

    defp hear_all(messages) do
      for {message, number} <- Enum.with_index(messages, 1),
          do: send(Process.whereis(Copies), {:store_copies, :peer2@nowhere, 1, number, message})

      :sys.get_state(Copies)
    end

    test "the limits hold", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      for k <- ~w(a b), do: put(tenant, k, 1)
      load(tenant)
      away(ctx)
      full = limits(%{max_entries: 2})
      assert Store.put(tenant, @ref, "c", 1, limits: full) == {:error, :store_full}
      assert :ok = Store.put(tenant, @ref, "a", 2, limits: full)
      small = limits(%{max_value_bytes: 10})
      big = String.duplicate("x", 100)
      assert Store.put(tenant, @ref, "a", big, limits: small) == {:error, :store_value_too_large}
    end

    test "a database that takes no changes is an outage for a store", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", 1)
      load(tenant)
      make_read_only(ctx)
      :ok = Copies.away(true)
      assert :ok = put(tenant, "k", 2)
      assert value(tenant, "k") == 2
      assert in_database(tenant, "k") == 1
    end

    test "a write that the database refuses is dropped and logged", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", 1)
      load(tenant)
      away(ctx)
      {:ok, 2, _} = increment(tenant, "k")
      behind(tenant, "k", "no number")
      back(ctx)
      raise_module_level(WriteBack, :error)
      assert capture_log(fn -> assert store_kept() == :ok end) =~ "was not stored"
      assert Table.kept_count() == 0
      assert in_database(tenant, "k") == "no number"
    end

    test "a write that the database refuses for now does not hold up the others",
         %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      load(tenant)
      away(ctx)
      for key <- ["a", "b", "c"], do: assert(put(tenant, key, key) == :ok)

      # Refuses whichever key comes first.
      [first | others] = Table.kept_keys(nil, 10)
      {_store, {_store_key, refused}} = first

      Repo.query!(
        "ALTER TABLE pipeline_store_entries ADD CONSTRAINT refused_for_now " <>
          "CHECK (key <> '#{refused}') NOT VALID"
      )

      back(ctx)
      raise_module_level(WriteBack, :error)

      log =
        capture_log(fn ->
          assert_eventually(fn ->
            assert WriteBack.run(fn _load -> {nil, nil} end) == {:wait, 10_000}
            assert Table.kept_keys(nil, 10) == [first]
          end)
        end)

      assert log =~ "is tried again"
      for {_store, {_store_key, key}} <- others, do: assert(in_database(tenant, key) == key)

      Repo.query!("ALTER TABLE pipeline_store_entries DROP CONSTRAINT refused_for_now")
      store_kept()
      assert in_database(tenant, refused) == refused
    end

    test "the file has the copies and what is to be stored", %{tenant: tenant} = ctx do
      persistent(tenant, %{during_outage: :read_write})
      put(tenant, "k", 1)
      put(tenant, "l", "x")
      load(tenant)
      away(ctx)
      {:ok, 2, _} = increment(tenant, "k")
      path = Path.join(System.tmp_dir!(), "stores-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(path) end)
      :ok = Copies.save(path)
      for {key, _write, _state} <- Table.all_kept(), do: forget(key)
      Copies.reconcile([])
      assert value(tenant, "k") == {:error, :store_unavailable}

      :ok = Copies.restore(path)
      assert value(tenant, "k") == 2
      assert value(tenant, "l") == "x"
      assert {:ok, 3, _} = increment(tenant, "k")
      back(ctx)
      assert store_kept() == :ok
      assert in_database(tenant, "k") == 3
    end
  end
end
