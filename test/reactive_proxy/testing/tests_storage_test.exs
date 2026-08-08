defmodule ReactiveProxy.Testing.TestsStorageTest do
  @moduledoc """
  Regression tests for the compilation-status ETS cache: the per-type
  read-modify-write paths (available_versions_by_type / active_versions) must
  read fresh state and invalidate after writing. Before the fix, compiling or
  activating mocks and then spies within the 60s cache TTL clobbered the mock
  entry with the stale cached map.
  """
  use ReactiveProxy.DataCase, async: false
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Testing.TestsStorage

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
end
