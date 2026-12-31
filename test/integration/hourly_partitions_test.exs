defmodule Alternera.Integration.HourlyPartitionsTest do
  @moduledoc """
  A tenant with hour partitions, end to end on the database: what is created,
  where a row lands, what retention drops, both directions of an interval
  change, and the body files of an hour.
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table: hence
  # async: false. See `Partition.Manager.create_tenant_partition/2`.
  use Alternera.DataCase, async: false

  import Alternera.PartitionTestHelpers, only: [clear_default_partition!: 1]
  import Ecto.Query, only: [from: 2]

  alias Alternera.Accounts.Tenant
  alias Alternera.BodyStorage
  alias Alternera.Partition.FileCleanup
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Partition.Period
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Repo
  alias Alternera.TestHelpers
  alias Alternera.Workers.HourlyPartitionBoot
  alias Alternera.Workers.PartitionCleanupWorker
  alias Alternera.Workers.PartitionMaintenanceWorker
  alias Ecto.Adapters.SQL

  @hourly [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :pipeline_executions,
    :inbound_connections,
    :outbound_connections
  ]

  setup do
    tenant = TestHelpers.create_tenant(%{partition_interval: :hour})
    :ok = Manager.create_tenant_partition(:http_exchanges, tenant.id)
    on_exit(fn -> File.rm_rf(Path.join([BodyStorage.storage_root(), "tenants", tenant.id])) end)
    %{tenant: tenant}
  end

  describe "creation" do
    test "traffic tables get hours for two days, the others days", %{tenant: tenant} do
      PartitionMaintenanceWorker.maintain_tenant(tenant.id)

      by_table =
        Naming.table_types()
        |> Manager.list_periods(tenant.id)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

      assert by_table |> Map.keys() |> Enum.sort() == Enum.sort(Naming.table_types())

      for {table_type, periods} <- by_table do
        periods = Enum.sort(periods, Period)
        {interval, count} = if table_type in @hourly, do: {:hour, 49}, else: {:day, 29}

        assert Enum.all?(periods, &(&1.interval == interval)), "#{table_type}"
        assert length(periods) in [count, count + 1], "#{table_type}: #{length(periods)}"
        assert_no_gap(periods)
      end
    end

    test "the boot step creates what is missing", %{tenant: tenant} do
      # Partitions that ran out while the system was down.
      drop_all(tenant)
      hour = Period.current(:hour)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, Period.advance(hour, -30))

      assert :ok = HourlyPartitionBoot.run()

      assert exists?(tenant, hour)
      assert exists?(tenant, Period.advance(hour, 48))
    end

    test "a partition name with its hour stays within 63 bytes and parses back" do
      period = Period.new(:hour, ~U[2026-03-16 05:00:00Z])

      for table_type <- Naming.table_types() do
        name = Naming.partition_name(table_type, Ecto.UUID.generate(), period)
        assert byte_size(name) <= 63

        assert {:ok, %{table_type: ^table_type, period: ^period}} =
                 Naming.parse_partition_name(name)
      end
    end
  end

  describe "bounds and routing" do
    test "a row lands in its hour, at the edges of the hour and of the day", %{tenant: tenant} do
      last = Period.new(:hour, ~U[2026-03-16 23:00:00Z])
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, Period.advance(last, -1))
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, last)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, Period.advance(last, 1))

      for {instant, suffix} <- [
            {~U[2026-03-16 22:59:59.999Z], "h2026031622"},
            {~U[2026-03-16 23:00:00.000Z], "h2026031623"},
            {~U[2026-03-16 23:59:59.999Z], "h2026031623"},
            {~U[2026-03-17 00:00:00.000Z], "h2026031700"}
          ] do
        assert partition_of(insert_exchange(tenant, instant)) =~ ~r/_#{suffix}$/
      end
    end

    test "the default read window prunes the hours before it", %{tenant: tenant} do
      now = DateTime.utc_now()
      old = Period.advance(Period.current(:hour), -30)
      recent = Period.advance(Period.current(:hour), -2)

      for period <- [old, recent],
          do: :ok = Manager.create_time_partition(:http_exchanges, tenant.id, period)

      from_id = tenant.id |> TrafficQuery.default_lookback_start(now) |> UUIDv7.from_datetime()

      query =
        from e in HttpExchange,
          where: e.tenant_id == ^tenant.id and e.id >= ^from_id,
          select: e.id

      plan = SQL.explain(Repo, :all, query)
      assert plan =~ name(tenant, recent)
      refute plan =~ name(tenant, old)
    end

    test "rows of an hour without a partition are moved out of the top default", %{tenant: tenant} do
      clear_default_partition!(:http_exchanges)
      drop_all(tenant)
      Repo.query!(~s(DROP TABLE "#{Naming.tenant_partition_name(:http_exchanges, tenant.id)}"))

      hour = Period.advance(Period.current(:hour), -4)
      first = insert_exchange(tenant, hour.start_at)
      second = insert_exchange(tenant, DateTime.add(hour.end_at, 1, :second))
      assert partition_of(first) == Naming.default_partition(:http_exchanges)

      PartitionMaintenanceWorker.move_misrouted_rows_for_table(:http_exchanges)

      assert partition_of(first) == name(tenant, hour)
      assert partition_of(second) == name(tenant, Period.advance(hour, 1))
    end
  end

  describe "retention" do
    test "drops the hours past it and keeps the rest", %{tenant: tenant} do
      tenant = set(tenant, %{http_exchanges_retention: 3})
      hour = Period.current(:hour)

      for n <- 0..6,
          do:
            :ok =
              Manager.create_time_partition(:http_exchanges, tenant.id, Period.advance(hour, -n))

      assert %{failed: 0} = PartitionCleanupWorker.cleanup_tenant(tenant)

      for n <- 1..3, do: assert(exists?(tenant, Period.advance(hour, -n)))
      # An hour later than the test began is possible, never earlier.
      for n <- 5..6, do: refute(exists?(tenant, Period.advance(hour, -n)))
      assert exists?(tenant, hour)
    end

    test "0 keeps every hour", %{tenant: tenant} do
      tenant = set(tenant, %{http_exchanges_retention: 0})
      old = Period.advance(Period.current(:hour), -900)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, old)

      PartitionCleanupWorker.cleanup_tenant(tenant)
      assert exists?(tenant, old)
    end

    test "a skipped run does not count as the last cleanup", %{tenant: tenant} do
      set(tenant, %{cleanup_interval_hours: 2})
      job = %Oban.Job{args: %{"tenant_id" => tenant.id}}

      completed_cleanup(tenant, 60)
      assert {:cancel, _reason} = PartitionCleanupWorker.perform(job)
    end

    test "a run a few minutes short of the interval is due", %{tenant: tenant} do
      set(tenant, %{cleanup_interval_hours: 2})
      completed_cleanup(tenant, 118)

      assert :ok = PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})
    end

    @tag :use_oban_repo
    test "the hourly tick is for hourly tenants alone", %{tenant: tenant} do
      weekly = TestHelpers.create_tenant()

      Oban.Testing.with_testing_mode(:manual, fn ->
        PartitionCleanupWorker.perform(%Oban.Job{args: %{"partition_interval" => "hour"}})
      end)

      queued =
        Alternera.ObanRepo.all(
          from j in Oban.Job,
            where: j.worker == "Alternera.Workers.PartitionCleanupWorker",
            select: fragment("?->>'tenant_id'", j.args)
        )

      assert tenant.id in queued
      refute weekly.id in queued
    end
  end

  describe "a changed interval" do
    test "week to hour waits for the weeks to run out" do
      tenant = TestHelpers.create_tenant(%{partition_interval: :week})
      PartitionMaintenanceWorker.maintain_tenant(tenant.id)
      weeks_end = tenant |> periods() |> Enum.map(& &1.end_at) |> Enum.max(DateTime)
      tenant = set(tenant, %{partition_interval: :hour})

      PartitionMaintenanceWorker.maintain_tenant(tenant.id)

      assert Enum.all?(periods(tenant), &(&1.interval == :week))
      assert partition_of(insert_exchange(tenant, DateTime.utc_now())) =~ ~r/_\d{4}w\d{2}$/

      assert %{configured_interval: :hour, old_intervals: [:week], effective_date: date} =
               Manager.pending_interval_transition(tenant.id, :hour)

      assert date == DateTime.to_date(weeks_end)
    end

    test "hours start where a day partition ends" do
      tenant = TestHelpers.create_tenant(%{partition_interval: :day})
      drop_all(tenant)
      today = Period.current(:day)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, today)
      tenant = set(tenant, %{partition_interval: :hour})

      PartitionMaintenanceWorker.maintain_tenant(tenant.id)

      periods = periods(tenant)
      assert Enum.at(periods, 1).interval == :hour
      assert Enum.at(periods, 1).start_at == today.end_at
      assert_no_gap(periods)
    end

    for interval <- [:day, :week, :month] do
      test "hour to #{interval} leaves no time without a partition", %{tenant: tenant} do
        PartitionMaintenanceWorker.maintain_tenant(tenant.id)
        tenant = set(tenant, %{partition_interval: unquote(interval)})

        PartitionMaintenanceWorker.maintain_tenant(tenant.id)

        periods = periods(tenant)
        assert_no_gap(periods)
        assert List.last(periods).interval == unquote(interval)

        assert %{old_intervals: old} =
                 Manager.pending_interval_transition(tenant.id, unquote(interval))

        assert :hour in old
      end
    end

    test "an hourly tenant's day tables are not a pending change", %{tenant: tenant} do
      PartitionMaintenanceWorker.maintain_tenant(tenant.id)
      assert Manager.pending_interval_transition(tenant.id, :hour) == nil
    end
  end

  describe "a disabled tenant" do
    test "has its partitions before it is enabled again", %{tenant: tenant} do
      drop_all(tenant)
      tenant = set(tenant, %{disabled: true})

      enable = fn context ->
        tenant
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_context(context)
        |> Ash.Changeset.for_update(:update_basic, %{disabled: false}, authorize?: false)
        |> Ash.update!()
      end

      refute enable.(%{provision_sync: true}).disabled
      assert exists?(tenant, Period.current(:hour))
      assert partition_of(insert_exchange(tenant, DateTime.utc_now())) =~ ~r/_h\d{10}$/
    end
  end

  describe "body files" do
    setup %{tenant: tenant} do
      drop_all(tenant)
      day = Date.add(Date.utc_today(), -2)
      %{ten: Period.new(:hour, DateTime.new!(day, ~T[10:00:00])), day: day}
    end

    test "an hour takes its own files and leaves its neighbours'", %{
      tenant: tenant,
      ten: ten,
      day: day
    } do
      eleven = Period.advance(ten, 1)
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, eleven)

      first = body_file(tenant, day, ten.start_at)
      last = body_file(tenant, day, DateTime.add(ten.end_at, -1, :millisecond))
      next = body_file(tenant, day, eleven.start_at)
      unknown = body_file(tenant, day, nil)

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, ten)

      refute File.exists?(first)
      refute File.exists?(last)
      assert File.exists?(next)
      assert File.exists?(unknown)
    end

    test "the last hour of a day takes the directory", %{tenant: tenant, ten: ten, day: day} do
      unknown = body_file(tenant, day, nil)

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, ten)

      refute File.exists?(Path.dirname(unknown))
    end

    test "the day's directory stays when its partitions cannot be listed", ctx do
      %{tenant: tenant, ten: ten, day: day} = ctx
      dropped = body_file(tenant, day, ten.start_at)
      kept = body_file(tenant, day, ten.end_at)

      # A database that does not answer.
      down =
        start_supervised!(
          {Repo,
           name: nil,
           pool: DBConnection.ConnectionPool,
           pool_size: 1,
           port: 1,
           queue_target: 10,
           queue_interval: 10}
        )

      up = Repo.put_dynamic_repo(down)
      assert {:error, _down} = Manager.fetch_periods([:http_exchanges], tenant.id)
      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, ten)
      Repo.put_dynamic_repo(up)

      refute File.exists?(dropped)
      assert File.exists?(kept)
    end

    test "the current hour keeps its files when it is truncated", %{tenant: tenant} do
      file = body_file(tenant, Date.utc_today(), DateTime.utc_now())

      assert :ok =
               FileCleanup.delete_period_files(:http_exchanges, tenant.id, Period.current(:hour))

      assert File.exists?(file)
    end

    test "retention drops an hour with its files", %{tenant: tenant, ten: ten, day: day} do
      tenant = set(tenant, %{http_exchanges_retention: 24})
      :ok = Manager.create_time_partition(:http_exchanges, tenant.id, ten)
      file = body_file(tenant, day, ten.start_at)

      assert %{failed: 0, files_failed: 0} = PartitionCleanupWorker.cleanup_tenant(tenant)

      refute exists?(tenant, ten)
      refute File.exists?(file)
    end
  end

  defp set(tenant, attrs) do
    # Past the actions' limits on purpose: a retention of 3 hours keeps the
    # test's partitions few.
    {1, _} =
      Repo.update_all(from(t in Tenant, where: t.id == ^tenant.id), set: Keyword.new(attrs))

    Repo.get!(Tenant, tenant.id)
  end

  defp periods(tenant) do
    [:http_exchanges]
    |> Manager.list_periods(tenant.id)
    |> Enum.map(&elem(&1, 1))
    |> Enum.sort(Period)
  end

  defp drop_all(tenant) do
    :ok = Manager.create_tenant_partition(:http_exchanges, tenant.id)

    for period <- periods(tenant),
        do: :ok = Manager.drop_time_partition(:http_exchanges, tenant.id, period)
  end

  defp assert_no_gap(periods) do
    for [a, b] <- Enum.chunk_every(periods, 2, 1, :discard) do
      assert a.end_at == b.start_at,
             "#{Period.name_suffix(a)} and #{Period.name_suffix(b)} do not meet"
    end
  end

  defp name(tenant, period), do: Naming.partition_name(:http_exchanges, tenant.id, period)

  defp exists?(tenant, period) do
    %{rows: [[exists]]} =
      Repo.query!("SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)", [
        name(tenant, period)
      ])

    exists
  end

  defp insert_exchange(tenant, instant) do
    id = UUIDv7.from_datetime(instant)

    Repo.query!(
      "INSERT INTO http_exchanges (id, method, url, tenant_id) VALUES ($1, $2, $3, $4)",
      [
        Ecto.UUID.dump!(id),
        "GET",
        "https://example.com/hourly",
        Ecto.UUID.dump!(tenant.id)
      ]
    )

    id
  end

  defp partition_of(id) do
    %{rows: [[partition]]} =
      Repo.query!("SELECT tableoid::regclass::text FROM http_exchanges WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    partition
  end

  defp completed_cleanup(tenant, minutes_ago) do
    at = DateTime.add(DateTime.utc_now(), -minutes_ago, :minute)

    Repo.insert!(%Oban.Job{
      worker: "Alternera.Workers.PartitionCleanupWorker",
      queue: "maintenance",
      args: %{"tenant_id" => tenant.id},
      state: "completed",
      completed_at: at
    })
  end

  defp body_file(tenant, day, instant) do
    dir = BodyStorage.date_dir(tenant.id, day)
    File.mkdir_p!(dir)
    id = if instant, do: UUIDv7.from_datetime(instant), else: Ecto.UUID.generate()
    path = Path.join(dir, "#{id}-response_orders.json")
    File.write!(path, "{}")
    path
  end
end
