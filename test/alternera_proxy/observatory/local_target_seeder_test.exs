defmodule AlterneraProxy.Observatory.LocalTargetSeederTest do
  @moduledoc """
  Tests for `Observatory.LocalTargetSeeder` (027): idempotent boot-time
  creation of the local target, tenant resolution by name, one-time import of
  the legacy API-key files, and graceful degradation when either is missing.
  """
  # async: false — `setup` raises LocalTargetSeeder's log level, which is
  # global, and the async TestWorker tests seed the same unique "local"
  # target for legacy runs, so their logs would reach this module's
  # `capture_log` and their inserts would queue on the name's unique index.
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  require Ash.Query

  alias AlterneraProxy.Observatory.LocalTargetSeeder
  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.TestHelpers

  @actor AlterneraProxy.SystemActor.new()

  setup do
    # Test env runs with logger level :none; raise it for THIS module so
    # capture_log sees the seeder's warnings. Module-scoped, not
    # `Logger.configure/1`: the primary level is global, and raising it there
    # spills every other test's and background worker's logs into the output.
    Logger.put_module_level(AlterneraProxy.Observatory.LocalTargetSeeder, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxy.Observatory.LocalTargetSeeder) end)
    :ok
  end

  defp key_dir_with(files) do
    dir = Path.join(System.tmp_dir!(), "seeder-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    Enum.each(files, fn {name, content} ->
      File.write!(Path.join(dir, name), content)
    end)

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  defp local_targets do
    Target
    |> Ash.Query.filter(is_local == true)
    |> Ash.read!(actor: @actor)
  end

  test "creates the local target with tenants and imported keys" do
    system_tenant = TestHelpers.create_tenant(%{name: "System Test"})
    load_tenant = TestHelpers.create_tenant(%{name: "Load Test"})

    key_dir =
      key_dir_with([
        {".system_test_api_key", "sys-key-from-file\n"},
        {".load_test_api_key", "load-key-from-file\n"}
      ])

    assert {:ok, target} = LocalTargetSeeder.seed(key_dir: key_dir)

    assert target.is_local == true
    assert target.enabled == true
    assert target.system_tenant_id == system_tenant.id
    assert target.load_tenant_id == load_tenant.id
    assert {:ok, "sys-key-from-file"} = Target.get_decrypted_system_api_key(target)
    assert {:ok, "load-key-from-file"} = Target.get_decrypted_load_api_key(target)
  end

  test "is idempotent — second seed does not duplicate or overwrite edits" do
    TestHelpers.create_tenant(%{name: "System Test"})
    TestHelpers.create_tenant(%{name: "Load Test"})
    key_dir = key_dir_with([])

    assert {:ok, target} = LocalTargetSeeder.seed(key_dir: key_dir)

    {:ok, edited} =
      target
      |> Ash.Changeset.for_update(:update, %{proxy_host: "192.168.1.50"}, actor: @actor)
      |> Ash.update()

    assert {:ok, second} = LocalTargetSeeder.seed(key_dir: key_dir)

    assert second.id == target.id
    assert [only] = local_targets()
    assert only.id == target.id
    # User edit preserved — seeding never overwrites an existing local target
    assert only.proxy_host == edited.proxy_host
  end

  test "missing tenants and key files degrade gracefully with a warning" do
    key_dir = key_dir_with([])

    log =
      capture_log(fn ->
        assert {:ok, target} = LocalTargetSeeder.seed(key_dir: key_dir)
        assert target.system_tenant_id == nil
        assert target.load_tenant_id == nil
        assert {:ok, nil} = Target.get_decrypted_system_api_key(target)
      end)

    assert log =~ "local target"
  end
end
