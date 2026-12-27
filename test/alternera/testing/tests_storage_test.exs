defmodule Alternera.Testing.TestsStorageTest do
  @moduledoc """
  Regression tests for the compilation-status ETS cache: the per-type
  read-modify-write paths (available_versions_by_type / active_versions) must
  read fresh state and invalidate after writing. Before the fix, compiling or
  activating mocks and then spies within the 60s cache TTL clobbered the mock
  entry with the stale cached map.
  """
  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.Testing.TestsStorage

  setup do
    tenant_id = create_tenant().id
    TestsStorage.init_cache()
    TestsStorage.invalidate_cache(tenant_id)
    on_exit(fn -> TestsStorage.invalidate_cache(tenant_id) end)
    %{tenant_id: tenant_id}
  end

  test "recording one type's compilation does not clobber the other type's versions",
       %{tenant_id: tenant_id} do
    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :mock, 1, "hash1", 100)

    # Warm the cache with the post-mock state the way the request path would
    assert {:ok, _} = TestsStorage.get_compilation_status(tenant_id)

    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :mock, 2, "hash2", 100)

    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :spy, 1, "hash3", 100)

    TestsStorage.invalidate_cache(tenant_id)
    assert {:ok, status} = TestsStorage.get_compilation_status(tenant_id)
    assert status.available_versions_by_type == %{"mock" => [2, 1], "spy" => [1]}
  end

  test "recording a compilation is visible to cached readers immediately",
       %{tenant_id: tenant_id} do
    # Cache the pre-compilation state (not_found)
    assert {:error, :not_found} = TestsStorage.get_compilation_status(tenant_id)

    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :mock, 1, "hash1", 100)

    # Without post-write invalidation this still returns the cached :not_found
    assert {:ok, status} = TestsStorage.get_compilation_status(tenant_id)
    assert status.available_versions_by_type == %{"mock" => [1]}
  end

  test "activating one type does not clobber the other type's activation",
       %{tenant_id: tenant_id} do
    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :mock, 1, "hash1", 100)

    assert {:ok, _} =
             TestsStorage.record_successful_compilation_by_type(tenant_id, :spy, 1, "hash2", 100)

    assert {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :mock, 1)

    # Warm the cache between the two activations
    assert {:ok, _} = TestsStorage.get_compilation_status(tenant_id)

    assert {:ok, _} = TestsStorage.set_active_version_by_type(tenant_id, :spy, 1)

    assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant_id, :mock)
    assert {:ok, 1} = TestsStorage.get_active_version_by_type(tenant_id, :spy)
  end

  describe "a failed status read" do
    # An id the query rejects: the read fails rather than returning no rows,
    # which is what a database error looks like from here.
    @unreadable_tenant "not-a-uuid"

    test "is returned, not raised, when it is asked for twice" do
      TestsStorage.init_cache()
      on_exit(fn -> TestsStorage.invalidate_cache(@unreadable_tenant) end)

      assert {:error, _} = TestsStorage.get_compilation_status(@unreadable_tenant)

      # The second call used to read the FIRST call's cached error and raise
      # CaseClauseError. `H2HolderCodec.match_before_dispatch/3` rescues that
      # as a miss, so one failed read stopped every mock and spy for the
      # tenant until the entry expired.
      assert {:error, _} = TestsStorage.get_compilation_status(@unreadable_tenant)

      # The hot path asks through this one, and its callers fall back to
      # interpreted matching on an error rather than losing the match.
      assert {:error, _} = TestsStorage.compiled_enabled?(@unreadable_tenant)
    end

    test "answers for a few seconds, not for the status cache's TTL" do
      TestsStorage.init_cache()
      on_exit(fn -> TestsStorage.invalidate_cache(@unreadable_tenant) end)

      assert {:error, _} = TestsStorage.get_compilation_status(@unreadable_tenant)

      # A query failure says nothing about the tenant: it is kept only long
      # enough that an outage costs one read every few seconds, not two per
      # request, and never for the minute a status is.
      assert [{@unreadable_tenant, {:error, _}, expiry}] =
               :ets.lookup(:test_compilation_status_cache, @unreadable_tenant)

      assert expiry - System.monotonic_time(:millisecond) <= 5_000
    end

    test "answers with the status cached before it, when there is one" do
      TestsStorage.init_cache()
      on_exit(fn -> TestsStorage.invalidate_cache(@unreadable_tenant) end)

      # An expired entry: what a tenant has once its status's minute is up.
      stale = {:error, :not_found}
      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(:test_compilation_status_cache, {@unreadable_tenant, stale, expired})

      assert stale == TestsStorage.get_compilation_status(@unreadable_tenant)

      assert [{@unreadable_tenant, ^stale, expiry}] =
               :ets.lookup(:test_compilation_status_cache, @unreadable_tenant)

      assert expiry > System.monotonic_time(:millisecond)
      assert expiry - System.monotonic_time(:millisecond) <= 5_000
    end

    # With the database away a read waits out the pool's queue (seconds):
    # with a stale status to answer with, the read is given up after two.
    test "behind a stale status, a slow read is given up after two seconds", %{
      tenant_id: tenant_id
    } do
      stale = {:error, :not_found}
      expired = System.monotonic_time(:millisecond) - 1
      :ets.insert(:test_compilation_status_cache, {tenant_id, stale, expired})

      handler = {__MODULE__, make_ref()}
      test_pid = self()

      :telemetry.attach(
        handler,
        [:alternera, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test_pid or test_pid in Process.get(:"$callers", []),
            do: Process.sleep(10_000)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      {micros, answer} =
        :timer.tc(fn ->
          ExUnit.CaptureLog.with_log(fn -> TestsStorage.get_compilation_status(tenant_id) end)
        end)

      :telemetry.detach(handler)

      assert {^stale, _log} = answer
      # Well short of the read's ten, with room for a busy machine.
      assert micros < 9_000_000

      assert [{^tenant_id, ^stale, expiry}] =
               :ets.lookup(:test_compilation_status_cache, tenant_id)

      assert expiry > System.monotonic_time(:millisecond)
    end
  end
end
