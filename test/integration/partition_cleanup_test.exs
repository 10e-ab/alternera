defmodule AlterneraProxy.Integration.PartitionCleanupTest do
  @moduledoc """
  Integration test for partition cleanup workflow.

  Tests that:
  - Cleanup drops expired partitions
  - Cleanup deletes week's file directory
  - Cleanup time < 5 seconds for any volume
  - Cleanup preserves non-expired partitions
  """

  # `Manager.create_tenant_partition/1,2` takes ACCESS EXCLUSIVE on the shared
  # parent table and the sandbox transaction holds it for the rest of the test,
  # blocking every other async test's queries against that table. Not async —
  # see `Partition.Manager.create_tenant_partition/2`.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Partition.FileCleanup
  alias AlterneraProxy.Partition.Manager
  alias AlterneraProxy.Partition.Naming
  alias AlterneraProxy.Partition.Period
  alias AlterneraProxy.Workers.DataCleanupWorker
  alias AlterneraProxy.Workers.PartitionCleanupWorker

  setup do
    # Create test tenant
    tenant =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Cleanup Test Tenant #{System.unique_integer([:positive])}",
        http_exchanges_retention: 4
      })
      |> Ash.create!(authorize?: false)

    # Ensure tenant partition exists
    :ok = Manager.create_tenant_partition(tenant.id)

    on_exit(fn ->
      # Cleanup any test files — both storage layouts
      File.rm_rf(Path.join(FileCleanup.get_storage_dir(), tenant.id))
      File.rm_rf(Path.join([BodyStorage.storage_root(), "tenants", tenant.id]))
    end)

    %{tenant: tenant}
  end

  describe "cleanup drops expired partitions" do
    test "drops partitions older than retention period", %{tenant: tenant} do
      {year, week} = current_week()

      # Create partitions: current week and 8 weeks ago (expired with 4 week retention)
      :ok = Manager.create_week_partition(tenant.id, year, week)
      expired_week = week - 8
      {exp_year, exp_week} = normalize_week(year, expired_week)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      # Verify expired partition exists
      expired_name = Naming.week_partition_name(tenant.id, exp_year, exp_week)
      assert partition_exists?(expired_name)

      # Run cleanup
      :ok = PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Expired partition should be gone
      refute partition_exists?(expired_name)

      # Current partition should still exist
      current_name = Naming.week_partition_name(tenant.id, year, week)
      assert partition_exists?(current_name)
    end

    test "preserves partitions within retention period", %{tenant: tenant} do
      {year, week} = current_week()

      # Create partitions for last 3 weeks (all within 4 week retention)
      :ok = Manager.create_week_partition(tenant.id, year, week)
      :ok = Manager.create_week_partition(tenant.id, year, week - 1)
      :ok = Manager.create_week_partition(tenant.id, year, week - 2)

      # Run cleanup
      :ok = PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # All partitions should still exist
      assert partition_exists?(Naming.week_partition_name(tenant.id, year, week))
      assert partition_exists?(Naming.week_partition_name(tenant.id, year, week - 1))
      assert partition_exists?(Naming.week_partition_name(tenant.id, year, week - 2))
    end
  end

  describe "manual cleanup (DataCleanupWorker with manual_trigger)" do
    # Run Cleanup Now after lowering retention: the operator expects the
    # partitions it expired to go now, not at the next three-hourly run.
    test "drops the partitions retention expired and reports it", %{tenant: tenant} do
      {year, week} = current_week()
      :ok = Manager.create_week_partition(tenant.id, year, week)
      {exp_year, exp_week} = normalize_week(year, week - 8)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)
      expired_name = Naming.week_partition_name(tenant.id, exp_year, exp_week)

      Phoenix.PubSub.subscribe(
        AlterneraProxy.PubSub,
        DataCleanupWorker.manual_cleanup_topic(tenant.id)
      )

      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{
                 args: %{"tenant_id" => tenant.id, "manual_trigger" => true}
               })

      refute partition_exists?(expired_name)
      assert partition_exists?(Naming.week_partition_name(tenant.id, year, week))
      assert stats.partitions_dropped >= 1
      assert stats.partitions_failed == 0

      tenant_id = tenant.id
      assert_receive {:manual_cleanup_finished, ^tenant_id, {:ok, ^stats}}
    end

    test "the scheduled DataCleanupWorker run leaves partitions to their own worker", %{
      tenant: tenant
    } do
      {year, week} = current_week()
      {exp_year, exp_week} = normalize_week(year, week - 8)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      Phoenix.PubSub.subscribe(
        AlterneraProxy.PubSub,
        DataCleanupWorker.manual_cleanup_topic(tenant.id)
      )

      assert {:ok, stats} =
               DataCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      assert partition_exists?(Naming.week_partition_name(tenant.id, exp_year, exp_week))
      refute Map.has_key?(stats, :partitions_dropped)
      refute_receive {:manual_cleanup_finished, _, _}
    end
  end

  describe "cleanup_tenant/1" do
    test "counts what it dropped", %{tenant: tenant} do
      {year, week} = current_week()
      {exp_year, exp_week} = normalize_week(year, week - 8)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      assert %{dropped: dropped, failed: 0, files_failed: 0} =
               PartitionCleanupWorker.cleanup_tenant(tenant)

      assert dropped >= 1
      refute partition_exists?(Naming.week_partition_name(tenant.id, exp_year, exp_week))
    end
  end

  describe "cleanup deletes week's file directory" do
    test "removes entire week directory when partition is dropped", %{tenant: tenant} do
      {year, week} = current_week()

      # Create an expired partition
      expired_week = week - 8
      {exp_year, exp_week} = normalize_week(year, expired_week)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      # Create test files for that week
      week_dir = create_week_files(tenant.id, exp_year, exp_week)
      assert File.exists?(week_dir)

      # Run cleanup
      :ok = PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})

      # Week directory should be gone
      refute File.exists?(week_dir)
    end

    test "handles missing directory gracefully", %{tenant: tenant} do
      {year, week} = current_week()

      # Create expired partition without files
      expired_week = week - 8
      {exp_year, exp_week} = normalize_week(year, expired_week)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      # Run cleanup - should not error
      assert :ok = PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})
    end
  end

  describe "cleanup time < 5 seconds" do
    @tag timeout: 10_000
    test "completes in under 5 seconds regardless of data volume", %{tenant: tenant} do
      {year, week} = current_week()

      # Create an expired partition
      expired_week = week - 8
      {exp_year, exp_week} = normalize_week(year, expired_week)
      :ok = Manager.create_week_partition(tenant.id, exp_year, exp_week)

      # Measure cleanup time
      {time_us, :ok} =
        :timer.tc(fn ->
          PartitionCleanupWorker.perform(%Oban.Job{args: %{"tenant_id" => tenant.id}})
        end)

      time_ms = time_us / 1000
      assert time_ms < 5000, "Cleanup took #{time_ms}ms, should be < 5000ms"
    end
  end

  describe "file cleanup" do
    test "delete_week_files/3 removes entire directory", %{tenant: tenant} do
      # An elapsed week: the period directory can no longer gain a writer.
      {year, week} = Period.to_year_week(elapsed_period())

      # Create files for a week
      week_dir = create_week_files(tenant.id, year, week)
      assert File.exists?(week_dir)
      refute Enum.empty?(File.ls!(week_dir))

      # Delete the week's files
      :ok = FileCleanup.delete_week_files(tenant.id, year, week)

      # Directory should be gone
      refute File.exists?(week_dir)
    end

    # The legacy tree is ONE directory for the whole period, so today cannot be
    # held back within it the way the date tree does. StreamingBodyCollector
    # (CONNECT and legacy H1) writes there for the current period and may hold
    # a file open — and truncate is offered for exactly that period.
    test "leaves the current period's directory alone", %{tenant: tenant} do
      {year, week} = current_week()
      week_dir = create_week_files(tenant.id, year, week)

      assert :ok = FileCleanup.delete_week_files(tenant.id, year, week)

      assert File.exists?(week_dir)
    end

    test "delete_week_files/3 is idempotent", %{tenant: tenant} do
      {year, _week} = current_week()

      # Delete non-existent week - should not error
      assert :ok = FileCleanup.delete_week_files(tenant.id, year, 99)
    end
  end

  describe "file cleanup covers the tree the recorders actually write" do
    # The regression these cover: cleanup only ever deleted the period tree
    # (`{tenant}/http/{period}/`) written by StreamingBodyCollector, while every
    # body spilled by the streaming path goes to the date tree
    # (`tenants/{tenant}/{YYYY}/{MM}/{DD}/`). Retention reported success and
    # left the bytes on disk forever.
    #
    # `elapsed_period/0` is a week that has already ended, which is what
    # retention and manual drop always act on. Today is deliberately out of
    # reach — see the "still being written" test below.
    test "the directory BodyStorage writes into is the one cleanup targets", %{tenant: tenant} do
      # The coupling itself, asserted directly: the writer and the sweeper
      # resolve the same directory for the same day, or bodies leak again.
      path =
        BodyStorage.generate_file_path(
          Ecto.UUID.generate(),
          tenant.id,
          "http://example.com/orders",
          "application/json"
        )

      assert Path.dirname(path) == BodyStorage.date_dir(tenant.id, Date.utc_today())
    end

    test "removes every day the period covers, and only those", %{tenant: tenant} do
      period = elapsed_period()

      first_day = write_body_file(tenant.id, period.start_date)
      last_day = write_body_file(tenant.id, Date.add(period.end_date, -1))
      # One day before the period starts belongs to the previous partition.
      previous_period = write_body_file(tenant.id, Date.add(period.start_date, -1))

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, period)

      refute File.exists?(first_day)
      refute File.exists?(last_day)
      assert File.exists?(previous_period)
    end

    # Truncate is offered for the CURRENT period and the proxy keeps recording
    # into it, so today's directory holds bodies for rows written after the
    # TRUNCATE as well as files still open for writing. It is reclaimed when
    # the period is later dropped instead.
    test "keeps today's directory, which live traffic is still writing into", %{tenant: tenant} do
      today = write_body_file(tenant.id, Date.utc_today())
      current = Period.from_date(:week, Date.utc_today())

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, current)

      assert File.exists?(today)
    end

    test "removes websocket payloads from their own subdirectory", %{tenant: tenant} do
      period = elapsed_period()
      payload = write_body_file(tenant.id, period.start_date, "ws")

      assert :ok = FileCleanup.delete_period_files(:websocket_messages, tenant.id, period)

      refute File.exists?(payload)
    end

    test "leaves http bodies alone when a websocket partition is dropped", %{tenant: tenant} do
      period = elapsed_period()
      body = write_body_file(tenant.id, period.start_date)

      assert :ok = FileCleanup.delete_period_files(:websocket_messages, tenant.id, period)

      assert File.exists?(body)
    end

    test "keeps sweeping after a day that cannot be deleted", %{tenant: tenant} do
      period = elapsed_period()

      blocked_dir = BodyStorage.date_dir(tenant.id, period.start_date)
      File.mkdir_p!(blocked_dir)
      File.write!(Path.join(blocked_dir, "body.json"), "stuck")
      File.chmod!(blocked_dir, 0o500)
      on_exit(fn -> File.chmod(blocked_dir, 0o700) end)

      # A root-owned runner ignores the mode bits, and then no failure can be
      # staged at all — the sweep-everything assertion below still holds, the
      # error-reporting one is simply not exercised there.
      probe = Path.join(blocked_dir, "probe")
      blocked? = File.write(probe, "x") != :ok
      File.rm(probe)

      later_day = write_body_file(tenant.id, Date.add(period.start_date, 1))

      result = FileCleanup.delete_period_files(:http_exchanges, tenant.id, period)

      # The stuck day did not strand the rest of the period. Nothing retries
      # this: the partition is already gone by the time cleanup runs.
      refute File.exists?(later_day)

      if blocked?, do: assert({:error, _reason} = result)
    end

    # A pipeline's held body (`Proxy.BodySpool`) is written to the same date
    # directory as the recorded bodies, so a spool its exchange never
    # released goes with the day's directory.
    test "removes a held body left in an elapsed day", %{tenant: tenant} do
      period = elapsed_period()
      dir = BodyStorage.date_dir(tenant.id, period.start_date)
      File.mkdir_p!(dir)
      held = Path.join(dir, "#{Ecto.UUID.generate()}-held-response_orders.json")
      File.write!(held, "held")

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, period)

      refute File.exists?(held)
    end

    test "never touches the tenant's mock body files", %{tenant: tenant} do
      # Mock bodies live at `{storage_dir}/{tenant_id}/` — the parent of the
      # period tree — and are owned by Testing.Test, not by retention.
      mock_dir = Path.join(FileCleanup.get_storage_dir(), tenant.id)
      File.mkdir_p!(mock_dir)
      mock_path = Path.join(mock_dir, "mock_response_#{System.unique_integer([:positive])}.bin")
      File.write!(mock_path, "mock body")

      assert :ok = FileCleanup.delete_period_files(:http_exchanges, tenant.id, elapsed_period())

      assert File.exists?(mock_path)
    end
  end

  # Helper functions

  defp current_week do
    {year, week} = :calendar.iso_week_number(Date.to_erl(Date.utc_today()))
    {year, week}
  end

  defp normalize_week(year, week) when week > 0, do: {year, week}
  defp normalize_week(year, week) when week <= 0, do: {year - 1, 52 + week}

  defp partition_exists?(partition_name) do
    query = "SELECT EXISTS (SELECT 1 FROM pg_class WHERE relname = $1)"
    {:ok, %{rows: [[exists]]}} = AlterneraProxy.Repo.query(query, [partition_name])
    exists
  end

  defp create_week_files(tenant_id, year, week) do
    week_str = "#{year}w#{String.pad_leading("#{week}", 2, "0")}"
    week_dir = Path.join([FileCleanup.get_storage_dir(), tenant_id, "http", week_str])

    # Create directory and some test files
    File.mkdir_p!(week_dir)

    for i <- 1..5 do
      record_dir = Path.join(week_dir, "record_#{i}")
      File.mkdir_p!(record_dir)
      File.write!(Path.join(record_dir, "body.json"), ~s({"test": #{i}}))
    end

    week_dir
  end

  # A week that ended before today, so every one of its days is eligible for
  # deletion (today's directory is deliberately held back).
  defp elapsed_period do
    Period.from_date(:week, Date.add(Date.utc_today(), -14))
  end

  defp write_body_file(tenant_id, date, subdir \\ nil) do
    dir = BodyStorage.date_dir(tenant_id, date, subdir)
    File.mkdir_p!(dir)

    path = Path.join(dir, "#{Ecto.UUID.generate()}_body.json")
    File.write!(path, ~s({"day": "#{Date.to_iso8601(date)}"}))

    path
  end
end
