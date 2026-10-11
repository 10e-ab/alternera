defmodule ReactiveProxy.TempFileCleanupHeldTest do
  @moduledoc """
  `TempFileCleanup`'s second pass: a body a pipeline held (`Proxy.BodySpool`,
  `<exchange>-held-<side>`) whose exchange process died before releasing
  it is removed once it is older than the age threshold; a younger one is
  kept. The spool files live in the tenants' date directories, so only
  today's and yesterday's are scanned.

  async: false — the body storage directory is global config.
  """
  use ExUnit.Case, async: false

  import ReactiveProxy.BodySpoolHelpers

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.TempFileCleanup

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

  # Tenant deletion removes the tenant's whole tree (`rm_rf`), held files
  # with it; partition retention removes whole date directories likewise
  # (`Partition.FileCleanup`).
  test "tenant deletion takes a held file with the tenant's tree" do
    path = held_file(Date.utc_today(), "ex5-held-request_x.bin", 0)
    assert BodyStorage.cleanup_tenant_files(@tenant_id) == :ok
    refute File.exists?(path)
  end
end
