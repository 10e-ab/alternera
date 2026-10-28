defmodule AlterneraProxy.Pipelines.CompilationVersionConflictTest do
  @moduledoc """
  H6 (multi-instance): two nodes compiling the SAME tenant can allocate the same
  next version (read-max-plus-one on each node) and race on the unique
  (tenant_id, version) insert. `CompilationSupervisor.compile_and_store_with_retry/4`
  recovers by recomputing the version and recompiling.

  The retry itself lives behind the supervisor's async compile task + same-node
  dedup, so this verifies the *mechanism* it relies on, deterministically:
    1. the unique (tenant_id, version) constraint rejects a duplicate version, and
    2. the loser can detect the taken version (`get_module`) and recover with the
       next version (`get_latest_version` advances).
  """
  # async: false — CompilationSupervisor does its work off the test process, so
  # the sandbox has to be in shared mode for the compile to reach the DB.
  use AlterneraProxy.DataCase, async: false
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.CompilationSupervisor
  alias AlterneraProxy.Pipelines.Storage

  defp module_name(tenant_id, version),
    do: "AlterneraProxy.CompiledPipelines.Tenant#{String.replace(tenant_id, "-", "")}_v#{version}"

  setup do
    %{tenant_id: create_tenant().id}
  end

  test "a duplicate version is rejected; the loser detects it and recovers with the next version",
       %{tenant_id: tenant_id} do
    version = 1

    # First store for (tenant, v1) wins.
    assert :ok =
             Storage.store_bytecode(tenant_id, version, module_name(tenant_id, version), <<1>>)

    # A concurrent (cross-node) compile that allocated the same version loses the
    # unique (tenant_id, version) insert.
    assert {:error, _} =
             Storage.store_bytecode(tenant_id, version, module_name(tenant_id, version), <<2>>)

    # version_taken?/2 primitive: the loser can tell its version was taken.
    assert {:ok, _module} = Storage.get_module(tenant_id, version)

    # Recovery: the next version is free, and get_next_version (read-max-plus-one)
    # will now advance past the winning row.
    assert {:ok, ^version} = Storage.get_latest_version(tenant_id)

    next = version + 1

    assert :ok = Storage.store_bytecode(tenant_id, next, module_name(tenant_id, next), <<3>>)
    assert {:ok, ^next} = Storage.get_latest_version(tenant_id)
  end

  test "distinct versions for the same tenant coexist", %{tenant_id: tenant_id} do
    assert :ok = Storage.store_bytecode(tenant_id, 1, module_name(tenant_id, 1), <<1>>)
    assert :ok = Storage.store_bytecode(tenant_id, 2, module_name(tenant_id, 2), <<2>>)

    assert {:ok, _} = Storage.get_module(tenant_id, 1)
    assert {:ok, _} = Storage.get_module(tenant_id, 2)
    assert {:ok, 2} = Storage.get_latest_version(tenant_id)
  end

  test "the happy path (no conflict) stores a module and advances the version through the retry helper",
       %{tenant_id: tenant_id} do
    # Drives the real synchronous compile through
    # do_compile_tenant -> compile_and_store_with_retry (success branch).
    assert :ok =
             CompilationSupervisor.compile_tenant(tenant_id,
               async: false,
               load_after_compile: false
             )

    assert {:ok, 1} = Storage.get_latest_version(tenant_id)

    # A second compile allocates max + 1 = 2 (no conflict, no retry).
    assert :ok =
             CompilationSupervisor.compile_tenant(tenant_id,
               async: false,
               load_after_compile: false
             )

    assert {:ok, 2} = Storage.get_latest_version(tenant_id)
  end
end
