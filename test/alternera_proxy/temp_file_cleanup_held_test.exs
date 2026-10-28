defmodule AlterneraProxy.TempFileCleanupHeldTest do
  @moduledoc """
  `TempFileCleanup`'s second pass: a body a pipeline held (`Proxy.BodySpool`,
  `<exchange>-held-<side>`) whose exchange process died before releasing
  it is removed once it is older than the age threshold; a younger one is
  kept. The spool files live in the tenants' date directories: the hourly
  pass reads today's and yesterday's, the daily and manual ones all of them.

  async: false — the body storage directory is global config.
  """
  use ExUnit.Case, async: false

  import AlterneraProxy.BodySpoolHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.TempFileCleanup

  @tenant_id "11111111-2222-4333-8444-555555555555"

  setup do
    spool_storage()
  end

  defp held_file(date, name, age_s) do
    dir = BodyStorage.date_dir(@tenant_id, date)
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, "held")
    File.touch!(path, System.os_time(:second) - age_s)
    path
  end

  test "an old held file is removed, a young one and a recorded body are kept" do
    today = Date.utc_today()
    old = held_file(today, "ex1-held-request_x.bin", 7_200)
    yesterday = held_file(Date.add(today, -1), "ex2-held-response_x.bin", 7_200)
    young = held_file(today, "ex3-held-request_x.bin", 60)
    recorded = held_file(today, "ex4_x.bin", 7_200)

    stats = TempFileCleanup.cleanup_held_bodies(:timer.hours(1))

    refute File.exists?(old)
    refute File.exists?(yesterday)
    assert File.exists?(young)
    assert File.exists?(recorded)
    assert stats.deleted_count == 2
  end

  test "only spool files and their links are swept, not a recorded body named like one" do
    today = Date.utc_today()
    entity = held_file(today, "ex6-held-request-entity_x.bin", 7_200)
    link = held_file(today, "ex7-held-response_x.bin.link-12", 7_200)
    recorded = held_file(today, "ex8_api-held-request_v1.json", 7_200)

    stats = TempFileCleanup.cleanup_held_bodies(:timer.hours(1))

    refute File.exists?(entity)
    refute File.exists?(link)
    assert File.exists?(recorded)
    assert stats.deleted_count == 2
  end

  test "a streamed rewrite's spool files are swept, a recorded body named like one is not" do
    today = Date.utc_today()
    request = held_file(today, "ex14-held-streamed-request_x.bin", 7_200)
    response = held_file(today, "ex15-held-streamed-response_x.bin", 7_200)
    recorded = held_file(today, "ex16_api-held-streamed-response_v1.json", 7_200)

    stats = TempFileCleanup.cleanup_held_bodies(:timer.hours(1))

    refute File.exists?(request)
    refute File.exists?(response)
    assert File.exists?(recorded)
    assert stats.deleted_count == 2
  end

  # A body held past midnight by an exchange that died later is in an
  # older date directory than the hourly pass reads.
  test "an orphan two days old is left by the hourly pass and removed by the full one" do
    two_days_ago = Date.add(Date.utc_today(), -2)
    orphan = held_file(two_days_ago, "ex9-held-response_x.bin", 7_200)
    young = held_file(two_days_ago, "ex10-held-request_x.bin", 60)
    recorded = held_file(two_days_ago, "ex11_x.bin", 7_200)

    ws_dir = BodyStorage.date_dir(@tenant_id, two_days_ago, "ws")
    File.mkdir_p!(ws_dir)
    ws = Path.join(ws_dir, "ex12-held-request_x.bin")
    File.write!(ws, "not a spool's directory")
    File.touch!(ws, System.os_time(:second) - 7_200)

    assert TempFileCleanup.cleanup_held_bodies(:timer.hours(1), :recent).deleted_count == 0
    assert File.exists?(orphan)

    stats = TempFileCleanup.cleanup_held_bodies(:timer.hours(1), :all)

    refute File.exists?(orphan)
    assert File.exists?(young)
    assert File.exists?(recorded)
    assert File.exists?(ws)
    assert stats.deleted_count == 1
  end

  test "a manual trigger reads every date directory" do
    orphan = held_file(Date.add(Date.utc_today(), -5), "ex13-held-call_x.bin", 7_200)

    assert {:ok, stats} = TempFileCleanup.trigger_cleanup()

    refute File.exists?(orphan)
    assert orphan in Enum.map(stats.deleted_files, & &1.path)
  end

  # Tenant deletion removes the tenant's whole tree (`rm_rf`), held files
  # with it; partition retention removes whole date directories likewise
  # (`Partition.FileCleanup`).
  test "tenant deletion takes a held file with the tenant's tree" do
    path = held_file(Date.utc_today(), "ex5-held-request_x.bin", 0)
    assert BodyStorage.cleanup_tenant_files(@tenant_id) == :ok
    refute File.exists?(path)
  end
end
