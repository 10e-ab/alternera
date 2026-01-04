#!/usr/bin/env elixir
# Performance test for partition cleanup
#
# Usage (with app already running):
#   mix run --no-start scripts/partition_performance_test.exs
#
# Or with custom row count:
#   mix run --no-start scripts/partition_performance_test.exs 50000
#
# This script:
# 1. Creates a test partition for a far-past week (2020w01)
# 2. Inserts N rows (default: 100,000)
# 3. Creates test files in the week directory
# 4. Times the partition drop operation
# 5. Times the file cleanup operation
# 6. Reports results

# Start only what we need (repos, not the full app with proxy server)
Application.ensure_all_started(:postgrex)
Application.ensure_all_started(:ecto_sql)
{:ok, _} = ReactiveProxy.Repo.start_link()
{:ok, _} = ReactiveProxy.TrafficRepo.start_link()

defmodule PartitionPerformanceTest do
  require Logger

  alias ReactiveProxy.Partition.{Manager, Naming, FileCleanup}
  alias ReactiveProxy.Repo

  @test_year 2020
  @test_week 1
  @default_row_count 100_000
  @file_count 1000
  @file_size 1024  # 1KB per file

  def run(row_count \\ @default_row_count) do
    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("Partition Cleanup Performance Test")
    IO.puts(String.duplicate("=", 60))
    IO.puts("Row count: #{format_number(row_count)}")
    IO.puts("File count: #{format_number(@file_count)}")
    IO.puts("")

    # Get a tenant to test with
    tenant_id = get_test_tenant()
    IO.puts("Using tenant: #{tenant_id}")

    # Ensure tenant partition exists
    :ok = Manager.create_tenant_partition(tenant_id)

    # Create test week partition
    IO.puts("\n1. Creating test partition for #{@test_year}w#{String.pad_leading("#{@test_week}", 2, "0")}...")
    :ok = Manager.create_week_partition(tenant_id, @test_year, @test_week)

    # Insert test rows
    IO.puts("\n2. Inserting #{format_number(row_count)} rows via TrafficRepo.insert_all...")
    {insert_time, :ok} = :timer.tc(fn -> insert_test_rows(tenant_id, row_count) end)
    insert_rate = row_count / (insert_time / 1_000_000)
    IO.puts("   Insert time: #{format_time(insert_time)}")
    IO.puts("   Insert rate: #{format_number(round(insert_rate))} rows/sec")

    # Verify row count
    actual_count = count_partition_rows(tenant_id)
    IO.puts("   Actual rows in partition: #{format_number(actual_count)}")

    # Create test files
    IO.puts("\n3. Creating #{format_number(@file_count)} test files...")
    {file_create_time, :ok} = :timer.tc(fn -> create_test_files(tenant_id) end)
    total_file_size = @file_count * @file_size
    IO.puts("   File creation time: #{format_time(file_create_time)}")
    IO.puts("   Total file size: #{format_bytes(total_file_size)}")

    # Time partition drop
    IO.puts("\n4. Dropping partition (#{format_number(actual_count)} rows)...")
    {drop_time, :ok} = :timer.tc(fn ->
      Manager.drop_partition(tenant_id, @test_year, @test_week)
    end)

    # Time file cleanup
    IO.puts("\n5. Deleting files...")
    {file_delete_time, :ok} = :timer.tc(fn ->
      FileCleanup.delete_week_files(tenant_id, @test_year, @test_week)
    end)

    # Report results
    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("RESULTS")
    IO.puts(String.duplicate("=", 60))

    drop_ms = drop_time / 1000
    file_ms = file_delete_time / 1000

    IO.puts("")
    IO.puts("INSERT PERFORMANCE (TrafficRepo.insert_all):")
    IO.puts("  Total time:  #{format_time(insert_time)}")
    IO.puts("  Row count:   #{format_number(actual_count)}")
    IO.puts("  Insert rate: #{format_number(round(insert_rate))} rows/sec")
    IO.puts("")
    IO.puts("CLEANUP PERFORMANCE:")
    IO.puts("  Partition drop: #{format_time(drop_time)} (#{format_number(actual_count)} rows)")
    IO.puts("  File cleanup:   #{format_time(file_delete_time)} (#{format_number(@file_count)} files)")
    IO.puts("")

    # Pass/fail assessment
    drop_passed = drop_ms < 1000
    file_passed = file_ms < 1000

    IO.puts("Performance targets (cleanup < 1 second):")
    IO.puts("  Partition drop: #{if drop_passed, do: "✓ PASSED", else: "✗ FAILED"}")
    IO.puts("  File cleanup:   #{if file_passed, do: "✓ PASSED", else: "✗ FAILED"}")
    IO.puts("")

    if drop_passed and file_passed do
      IO.puts("Overall: ✓ ALL TESTS PASSED")
      :ok
    else
      IO.puts("Overall: ✗ SOME TESTS FAILED")
      :error
    end
  end

  defp get_test_tenant do
    # Use dedicated PerformanceTest tenant (create if doesn't exist)
    alias ReactiveProxy.Accounts.Tenant

    case find_tenant_by_name("PerformanceTest") do
      {:ok, tenant_id} ->
        IO.puts("   Found existing PerformanceTest tenant")
        tenant_id

      :not_found ->
        IO.puts("   Creating PerformanceTest tenant...")
        tenant =
          Tenant
          |> Ash.Changeset.for_create(:create, %{name: "PerformanceTest"})
          |> Ash.create!(authorize?: false)

        tenant.id
    end
  end

  defp find_tenant_by_name(name) do
    import Ecto.Query

    case Repo.one(from t in "tenants", where: t.name == ^name, select: t.id) do
      nil -> :not_found
      id -> {:ok, Ecto.UUID.cast!(id)}
    end
  end

  defp insert_test_rows(tenant_id, row_count) do
    # Calculate date range for the test week
    week_start = Naming.week_start_date(@test_year, @test_week)

    # Use TrafficRepo.insert_all like the app does (async commits)
    batch_size = 1_000
    batches = div(row_count, batch_size)
    remainder = rem(row_count, batch_size)

    IO.write("   Progress: ")

    for batch <- 0..batches do
      count = if batch == batches, do: remainder, else: batch_size
      if count > 0 do
        insert_batch(tenant_id, week_start, count, batch)
        IO.write(".")
      end
    end

    IO.puts(" done")
    :ok
  end

  defp insert_batch(tenant_id, week_start, count, batch_num) do
    alias ReactiveProxy.TrafficRepo

    now = DateTime.utc_now()
    tenant_uuid = Ecto.UUID.dump!(tenant_id)

    records =
      1..count
      |> Enum.map(fn i ->
        # Spread requests across the week
        offset_seconds = rem(batch_num * 1000 + i, 7) * 86400 + rem(i, 3600)
        naive_req = NaiveDateTime.new!(week_start, ~T[00:00:00]) |> NaiveDateTime.add(offset_seconds, :second)
        naive_resp = NaiveDateTime.add(naive_req, 50, :millisecond)

        # Convert to UTC DateTime
        requested_at = %DateTime{
          year: naive_req.year, month: naive_req.month, day: naive_req.day,
          hour: naive_req.hour, minute: naive_req.minute, second: naive_req.second,
          microsecond: naive_req.microsecond, time_zone: "Etc/UTC", zone_abbr: "UTC",
          utc_offset: 0, std_offset: 0
        }
        responded_at = %DateTime{
          year: naive_resp.year, month: naive_resp.month, day: naive_resp.day,
          hour: naive_resp.hour, minute: naive_resp.minute, second: naive_resp.second,
          microsecond: naive_resp.microsecond, time_zone: "Etc/UTC", zone_abbr: "UTC",
          utc_offset: 0, std_offset: 0
        }

        # Build record like HttpExchangeRecorder.attrs_to_db_record does
        %{
          id: Ecto.UUID.dump!(Ecto.UUID.generate()),
          tenant_id: tenant_uuid,
          method: "GET",
          url: "https://example.com/perf-test/#{batch_num}/#{i}",
          status_code: 200,
          requested_at: requested_at,
          responded_at: responded_at,
          response_time_ms: 50,
          client_protocol: "HTTP/1.1",
          protocol_version: "HTTP/1.1",
          request_headers: %{"user-agent" => "PerformanceTest/1.0"},
          response_headers: %{"content-type" => "application/json"},
          query_params: %{},
          request_body_size: 0,
          response_body_size: 128,
          response_text_body: ~s({"status": "ok", "test_id": #{batch_num * 1000 + i}}),
          response_content_type: "application/json",
          response_storage_type: "inline_text",
          request_storage_type: nil,
          request_is_truncated: false,
          response_is_truncated: false,
          request_body_decompressed: false,
          response_body_decompressed: false,
          rules_applied: false,
          applied_rule_ids: [],
          test_executed: false,
          protocol_negotiated: false,
          http2_multiplexed: false,
          retry_count: 0,
          created_at: now
        }
      end)

    # Use TrafficRepo.insert_all - same as production code
    {inserted, _} = TrafficRepo.insert_all("http_exchanges", records, timeout: 60_000)

    if inserted != count do
      IO.puts("\n   Warning: Expected #{count}, inserted #{inserted}")
    end
  end

  defp count_partition_rows(tenant_id) do
    partition_name = Naming.week_partition_name(tenant_id, @test_year, @test_week)

    sql = "SELECT COUNT(*) FROM #{partition_name}"

    case Repo.query(sql) do
      {:ok, %{rows: [[count]]}} -> count
      _ -> 0
    end
  end

  defp create_test_files(tenant_id) do
    storage_dir = FileCleanup.get_storage_dir()
    week_path = Path.join([storage_dir, Naming.week_storage_path(tenant_id, @test_year, @test_week)])

    # Create directories and files
    content = String.duplicate("x", @file_size)

    for i <- 1..@file_count do
      record_id = "perf-test-#{i}"
      file_dir = Path.join([week_path, record_id])
      File.mkdir_p!(file_dir)
      File.write!(Path.join(file_dir, "body.txt"), content)
    end

    :ok
  end

  defp format_number(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.join(",")
    |> String.reverse()
  end

  defp format_time(microseconds) do
    cond do
      microseconds < 1_000 ->
        "#{microseconds} µs"

      microseconds < 1_000_000 ->
        "#{Float.round(microseconds / 1_000, 2)} ms"

      true ->
        "#{Float.round(microseconds / 1_000_000, 2)} s"
    end
  end

  defp format_bytes(bytes) do
    cond do
      bytes < 1024 ->
        "#{bytes} B"

      bytes < 1024 * 1024 ->
        "#{Float.round(bytes / 1024, 1)} KB"

      true ->
        "#{Float.round(bytes / (1024 * 1024), 1)} MB"
    end
  end
end

# Parse command line args
row_count =
  case System.argv() do
    [count_str | _] -> String.to_integer(count_str)
    [] -> 100_000
  end

# Run the test
PartitionPerformanceTest.run(row_count)
