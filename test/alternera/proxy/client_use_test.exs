defmodule Alternera.Proxy.ClientUseTest do
  @moduledoc """
  `Proxy.ClientUse`: every client's calls a minute, refusals by reason with
  an example, keys nobody has matched to the client's removed keys, and a
  key's last use, counted on the node and kept in the database by
  `ClientUse.Flusher`; and the places at the doors that count them
  (`ClientLimits.check_with_plan/5`, `ApiKeySignIn` through
  `ReverseSignIn.check/3`).

  async: false — the node's tables are named and shared, and a flush
  takes every row in them.
  """
  use Alternera.DataCase, async: false

  alias Alternera.Accounts.{ClientApiKey, ClientKeys, UsagePlan}
  alias Alternera.Proxy.{ApiKeySignIn, ClientLimits, ClientUse, ReverseSignIn}
  alias Alternera.Proxy.ClientLimits.Plans
  alias Alternera.Proxy.ClientUse.Flusher
  alias Alternera.TestHelpers
  alias Ecto.Adapters.SQL.Sandbox

  @now ~U[2026-12-15 10:20:30Z]

  setup do
    Sandbox.allow(Alternera.Repo, self(), Process.whereis(Flusher))
    clear_tables()
    on_exit(&clear_tables/0)

    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    site_id = Ecto.UUID.generate()

    client =
      TestHelpers.create_client(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})

    {:ok, tenant: tenant.id, admin: admin, client: client, site: site_id}
  end

  defp clear_tables do
    {calls, refusals, unknown, keys} = ClientUse.tables()

    Enum.each(
      [calls, refusals, unknown, keys, ClientUse.unknown_tenants_table()],
      &:ets.delete_all_objects/1
    )
  end

  defp s(at), do: DateTime.to_unix(at)
  defp day(at), do: s(at) - rem(s(at), 86_400)

  describe "calls" do
    test "are added up per client, site and minute; the minute under way waits", ctx do
      for _ <- 1..3, do: ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))
      ClientUse.client_call(ctx.tenant, :forward, ctx.client.id, s(@now))
      ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now) + 60)

      :ok = Flusher.flush(DateTime.add(@now, 60))

      assert minutes(ctx) == [
               {"forward", ~N[2026-12-15 10:20:00], 1},
               {"site:#{ctx.site}", ~N[2026-12-15 10:20:00], 3}
             ]

      # The next minute is flushed once it is over, and adds to what is there.
      ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))
      :ok = Flusher.flush(DateTime.add(@now, 120))

      assert minutes(ctx) == [
               {"forward", ~N[2026-12-15 10:20:00], 1},
               {"site:#{ctx.site}", ~N[2026-12-15 10:20:00], 4},
               {"site:#{ctx.site}", ~N[2026-12-15 10:21:00], 1}
             ]

      {calls, _, _, _} = ClientUse.tables()
      assert :ets.info(calls, :size) == 0
    end

    test "a request with no client is not counted, nor an internal replay", ctx do
      ClientUse.call(ctx.tenant, :forward, nil, s(@now))
      ClientUse.call(ctx.tenant, :forward, %{method: :jwt, subject: "s"}, s(@now))
      ClientUse.call(ctx.tenant, :forward, %{method: "internal", client_id: ctx.client.id})

      {calls, _, _, _} = ClientUse.tables()
      assert :ets.info(calls, :size) == 0
    end

    test "every client is counted at the door, on a plan or not", ctx do
      auth_info = %{method: :api_key, client_id: ctx.client.id}

      assert {:unlimited, nil} =
               ClientLimits.check_with_plan(
                 ctx.tenant,
                 %{site_id: ctx.site},
                 auth_info,
                 "203.0.113.9"
               )

      {calls, _, _, _} = ClientUse.tables()
      assert [{{_, _, site, _}, counter}] = :ets.tab2list(calls)
      assert site == ctx.site
      assert :atomics.get(counter, 1) == 1
    end

    test "a deleted client's rows are dropped, not kept failing", ctx do
      gone = Ecto.UUID.generate()
      ClientUse.client_call(ctx.tenant, ctx.site, gone, s(@now))
      ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))

      :ok = Flusher.flush(DateTime.add(@now, 60))

      assert [{_, _, 1}] = minutes(ctx)
      {calls, _, _, _} = ClientUse.tables()
      assert :ets.info(calls, :size) == 0
    end

    test "read back: calls a day, the busiest minute and calls a site", ctx do
      for _ <- 1..5, do: ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))
      ClientUse.client_call(ctx.tenant, :forward, ctx.client.id, s(@now) - 86_400)
      :ok = Flusher.flush(DateTime.add(@now, 60))

      assert {:ok, days} = ClientUse.calls_a_day(ctx.tenant, ctx.client.id, 3, @now)
      assert days == [{~D[2026-12-13], 0}, {~D[2026-12-14], 1}, {~D[2026-12-15], 5}]

      since = DateTime.add(@now, -7 * 86_400)

      assert {:ok, %{calls: 5, bucket: bucket}} =
               ClientUse.busiest_minute(ctx.tenant, ctx.client.id, since)

      assert bucket == "site:#{ctx.site}"

      assert {:ok, %{"forward" => 1} = by_site} =
               ClientUse.calls_a_site(ctx.tenant, ctx.client.id, since)

      assert by_site["site:#{ctx.site}"] == 5
    end
  end

  describe "refusals" do
    test "are counted by reason a day, with the newest as the example", ctx do
      ClientUse.refused(
        ctx.tenant,
        ctx.site,
        ctx.client.id,
        :rate_limited,
        "203.0.113.1",
        s(@now)
      )

      ClientUse.refused(
        ctx.tenant,
        ctx.site,
        ctx.client.id,
        :rate_limited,
        {203, 0, 113, 2},
        s(@now) + 5
      )

      ClientUse.refused(ctx.tenant, ctx.site, ctx.client.id, :key_ended, "203.0.113.3", s(@now))
      :ok = Flusher.flush(@now)

      # A later one on another tick adds to the day and becomes the example.
      ClientUse.refused(
        ctx.tenant,
        ctx.site,
        ctx.client.id,
        :rate_limited,
        "203.0.113.4",
        s(@now) + 9
      )

      :ok = Flusher.flush(@now)

      assert {:ok, [rate, ended]} = ClientUse.refusals(ctx.tenant, ctx.client.id, ~D[2026-12-15])
      assert %{reason: :rate_limited, refused: 3, example_address: "203.0.113.4"} = rate
      assert rate.example_at == DateTime.add(@now, 9)
      assert %{reason: :key_ended, refused: 1, example_address: "203.0.113.3"} = ended

      {_, refusals, _, _} = ClientUse.tables()
      assert :ets.info(refusals, :size) == 0
    end

    test "a plan's refusal is counted for the client at the door", ctx do
      plan =
        UsagePlan
        |> Ash.Changeset.for_create(
          :create,
          %{tenant_id: ctx.tenant, name: "one a day", quota_requests: 1, quota_period: :day},
          tenant: ctx.tenant
        )
        |> Ash.create!(authorize?: false)

      ctx.client
      |> Ash.Changeset.for_update(:update, %{usage_plan_id: plan.id}, tenant: ctx.tenant)
      |> Ash.update!(authorize?: false)

      tables = [
        plans: :ets.new(:plans, [:public, :set]),
        rate: :ets.new(:rate, [:public, :set]),
        quota: :ets.new(:quota, [:public, :set])
      ]

      :ok = Plans.load(tables[:plans], ctx.tenant)
      at = %{site_id: ctx.site, sign_in: :required}
      auth = %{method: :api_key, client_id: ctx.client.id}

      assert {:ok, _} = ClientLimits.check(ctx.tenant, at, auth, "203.0.113.5", tables)

      assert {:refuse, :quota_exceeded, _, _} =
               ClientLimits.check(ctx.tenant, at, auth, "203.0.113.5", tables)

      :ok = Flusher.flush(DateTime.add(DateTime.utc_now(), 60))

      assert {:ok, [%{reason: :quota_exceeded, refused: 1, example_address: "203.0.113.5"}]} =
               ClientUse.refusals(ctx.tenant, ctx.client.id, Date.utc_today())

      assert {:ok, %{} = by_site} =
               ClientUse.calls_a_site(
                 ctx.tenant,
                 ctx.client.id,
                 DateTime.add(DateTime.utc_now(), -3600)
               )

      assert by_site == %{"site:#{ctx.site}" => 1}
    end
  end

  describe "keys" do
    test "a key that signs in notes its minute; a newer minute moves it on", ctx do
      {:ok, key, text} = ClientKeys.make(ctx.tenant, ctx.client.id, "shop", ctx.admin)

      reverse = %{
        site_id: ctx.site,
        sign_in: :required,
        api_key_header: nil,
        client_ip: "203.0.113.7"
      }

      assert {:signed_in, _, _} =
               ReverseSignIn.check(reverse, [{"authorization", "Bearer " <> text}], ctx.tenant)

      :ok = Flusher.flush()
      first = last_used(key)
      assert %DateTime{} = first

      # An older minute never moves it back.
      ClientUse.key_used(key.id, DateTime.to_unix(first) - 600)
      :ok = Flusher.flush()
      assert last_used(key) == first

      ClientUse.key_used(key.id, DateTime.to_unix(first) + 120)
      :ok = Flusher.flush()
      assert last_used(key) == DateTime.add(first, 120)
    end

    test "an ended key, a site it may not use and a removed key are counted", ctx do
      {:ok, ended, ended_text} = ClientKeys.make(ctx.tenant, ctx.client.id, "old", ctx.admin)
      {:ok, _} = ClientKeys.end_now(ended, ctx.admin)
      {:ok, removed, removed_text} = ClientKeys.make(ctx.tenant, ctx.client.id, "gone", ctx.admin)
      :ok = ClientKeys.remove(removed, ctx.admin)
      {:ok, _ok, ok_text} = ClientKeys.make(ctx.tenant, ctx.client.id, "shop", ctx.admin)

      here = %{
        site_id: ctx.site,
        sign_in: :required,
        api_key_header: nil,
        client_ip: "203.0.113.8"
      }

      elsewhere = %{here | site_id: Ecto.UUID.generate()}
      check = &ReverseSignIn.check(&1, [{"authorization", "Bearer " <> &2}], ctx.tenant)

      assert {:failed, _} = check.(here, ended_text)
      assert {:failed, _} = check.(elsewhere, ok_text)
      assert {:failed, _} = check.(here, removed_text)
      assert {:failed, _} = check.(here, removed_text)

      # A key nobody ever had is counted for the tenant but matches no
      # removed key of the client.
      assert {:failed, _} = check.(here, ClientApiKey.key_prefix() <> String.duplicate("x", 32))

      :ok = Flusher.flush()
      today = Date.utc_today()

      assert {:ok, refusals} = ClientUse.refusals(ctx.tenant, ctx.client.id, today)

      assert refusals |> Enum.map(&{&1.reason, &1.refused}) |> Enum.sort() ==
               [{:key_ended, 1}, {:site_not_allowed, 1}]

      assert {:ok, [unknown]} = ClientUse.unknown_keys(ctx.tenant, ctx.client.id, today)
      assert unknown.key_hint == removed.key_hint
      assert unknown.address == "203.0.113.8"
      assert unknown.refused == 2
      assert %DateTime{} = unknown.removed_at
    end

    test "a client ID and secret removed twice counts its calls once", ctx do
      attrs = %{
        name: "Orders",
        client_id: ctx.client.id,
        tenant_id: ctx.tenant,
        existing_client_id: "orders-app",
        secret: "a-secret-from-the-old-platform"
      }

      [first, _second] =
        for _ <- 1..2 do
          {:ok, pair} = ClientApiKey.add_existing(attrs, actor: ctx.admin, tenant: ctx.tenant)
          :ok = ClientKeys.remove(pair, ctx.admin)
          pair
        end

      ClientUse.unknown_key(ctx.tenant, first.key_hash, "203.0.113.8")
      :ok = Flusher.flush()

      assert {:ok, [%{refused: 1}]} =
               ClientUse.unknown_keys(ctx.tenant, ctx.client.id, Date.utc_today())
    end

    test "a removed key of another client that starts the same is not shown", ctx do
      other = TestHelpers.create_client(%{id: ctx.tenant}, %{auth_methods: [:api_key]})
      {:ok, mine, _text} = ClientKeys.make(ctx.tenant, ctx.client.id, "mine", ctx.admin)
      :ok = ClientKeys.remove(mine, ctx.admin)

      # The other client's removed key has the same first characters but
      # another hash; something still sends it.
      theirs = ClientApiKey.hash("theirs")

      Repo.query!(
        "INSERT INTO client_api_keys_removed (id, tenant_id, client_id, key_hash, key_hint, removed_at) " <>
          "VALUES ($1, $2, $3, $4, $5, now())",
        [
          Ecto.UUID.dump!(Ecto.UUID.generate()),
          Ecto.UUID.dump!(ctx.tenant),
          Ecto.UUID.dump!(other.id),
          theirs,
          mine.key_hint
        ]
      )

      ClientUse.unknown_key(ctx.tenant, theirs, "198.51.100.2")
      :ok = Flusher.flush()

      today = Date.utc_today()
      assert {:ok, []} = ClientUse.unknown_keys(ctx.tenant, ctx.client.id, today)

      assert {:ok, [%{address: "198.51.100.2"}]} =
               ClientUse.unknown_keys(ctx.tenant, other.id, today)
    end

    test "a token's key notes its last use, and an ended one is refused by reason", ctx do
      {:ok, key, _text} = ClientKeys.make(ctx.tenant, ctx.client.id, "token", ctx.admin)

      assert {:ok, _client} =
               ApiKeySignIn.key_by_id(key.id, ctx.site, ctx.tenant, "203.0.113.11")

      {:ok, _} = ClientKeys.end_now(key, ctx.admin)
      ApiKeySignIn.clear()

      assert {:error, _} = ApiKeySignIn.key_by_id(key.id, ctx.site, ctx.tenant, "203.0.113.11")

      :ok = Flusher.flush()
      assert %DateTime{} = last_used(key)

      assert {:ok, [%{reason: :key_ended, refused: 1, example_address: "203.0.113.11"}]} =
               ClientUse.refusals(ctx.tenant, ctx.client.id, Date.utc_today())
    end
  end

  describe "unknown keys" do
    test "one tenant makes at most 1,000 new rows between flushes", ctx do
      other = Ecto.UUID.generate()
      {_, _, unknown, _} = ClientUse.tables()

      for n <- 1..1_001,
          do: ClientUse.unknown_key(ctx.tenant, "h#{n}", "203.0.113.1", s(@now))

      # A key already counted still counts, and another tenant has room.
      ClientUse.unknown_key(ctx.tenant, "h1", "203.0.113.1", s(@now))
      ClientUse.unknown_key(other, "h1", "203.0.113.1", s(@now))

      assert :ets.info(unknown, :size) == 1_001

      assert [{_key, 2, _at, nil}] =
               :ets.lookup(unknown, {ctx.tenant, "h1", "203.0.113.1", day(@now)})

      # A flush lets the tenant make new rows again.
      :ok = Flusher.flush(@now)
      ClientUse.unknown_key(ctx.tenant, "h1001", "203.0.113.1", s(@now))
      assert :ets.member(unknown, {ctx.tenant, "h1001", "203.0.113.1", day(@now)})
    end
  end

  describe "the flusher" do
    test "drops a count whose id is no UUID and writes the rest", ctx do
      ClientUse.client_call(ctx.tenant, ctx.site, "not-a-uuid", s(@now))
      ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))

      :ok = Flusher.flush(DateTime.add(@now, 60))

      assert minutes(ctx) == [{"site:#{ctx.site}", ~N[2026-12-15 10:20:00], 1}]
      {calls, _, _, _} = ClientUse.tables()
      assert :ets.info(calls, :size) == 0
    end

    test "writes everything it holds when it stops, the current minute too", ctx do
      ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id)
      before = Process.whereis(Flusher)

      :ok = GenServer.stop(Flusher)

      assert [{_bucket, _minute, 1}] = minutes(ctx)

      # Its supervisor starts it again, with empty tables, for the next test.
      wait_for_restart(before)
    end
  end

  test "the sweep keeps 31 days of minutes and 90 of refusals", ctx do
    ClientUse.client_call(ctx.tenant, ctx.site, ctx.client.id, s(@now))
    ClientUse.refused(ctx.tenant, ctx.site, ctx.client.id, :key_ended, nil, s(@now))
    ClientUse.unknown_key(ctx.tenant, ClientApiKey.hash("gone"), "203.0.113.1", s(@now))
    :ok = Flusher.flush(DateTime.add(@now, 60))

    assert Flusher.sweep(DateTime.add(@now, 30 * 86_400), 31, 90) == 0
    assert Flusher.sweep(DateTime.add(@now, 32 * 86_400), 31, 90) == 1
    assert Flusher.sweep(DateTime.add(@now, 91 * 86_400), 31, 90) == 2
  end

  defp minutes(ctx) do
    Repo.query!(
      "SELECT bucket, minute, calls FROM client_use_minutes WHERE tenant_id = $1 ORDER BY bucket, minute",
      [Ecto.UUID.dump!(ctx.tenant)]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp wait_for_restart(before, tries \\ 50) do
    case Process.whereis(Flusher) do
      pid when is_pid(pid) and pid != before ->
        :ok

      _not_yet when tries > 0 ->
        Process.sleep(10)
        wait_for_restart(before, tries - 1)
    end
  end

  defp last_used(key) do
    case Repo.query!("SELECT last_used_at FROM client_api_keys WHERE id = $1", [
           Ecto.UUID.dump!(key.id)
         ]).rows do
      [[nil]] -> nil
      [[at]] -> DateTime.from_naive!(at, "Etc/UTC")
    end
  end
end
