defmodule Alternera.StorageUsageTest do
  @moduledoc """
  A tenant's limit on body files and the disk's free space
  (`Alternera.StorageUsage`, `Alternera.StorageLimits`): what each writer of
  a body file does at the limit, and how the count follows the disk.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.BodyStorage
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.BodyTee
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.ScopedEnv
  alias Alternera.StorageLimits
  alias Alternera.StorageUsage
  alias Alternera.Testing.Test, as: TestResource

  @url "https://api.example.com/orders"
  @kib 1024

  setup do
    tenant = create_tenant()

    {:ok, tenant} =
      Ash.update(tenant, %{save_large_payload_to_file_domains: ["api.example.com"]},
        action: :update_recording,
        authorize?: false
      )

    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    on_exit(fn -> File.rm_rf(Path.join([BodyStorage.storage_root(), "tenants", tenant.id])) end)
    on_exit(fn -> File.rm_rf(Path.join(BodyStorage.storage_root(), tenant.id)) end)
    {:ok, tenant: tenant}
  end

  defp limits(limits) do
    ScopedEnv.put_test_override(
      :storage_limits,
      Keyword.merge([min_free_disk_bytes: 0], limits)
    )
  end

  # More free space than any disk has.
  defp disk_low, do: limits(min_free_disk_bytes: 1_000_000_000_000_000_000)

  defp body(kib), do: String.duplicate("a", kib * @kib)

  defp store(tenant, body) do
    BodyStorage.store_body(
      body,
      "text/plain",
      Ecto.UUID.generate(),
      tenant.id,
      nil,
      @url,
      tenant
    )
  end

  defp tee(tenant) do
    BodyTee.init(
      on_overflow: :spill_to_file,
      tenant_id: tenant.id,
      record_id: Ecto.UUID.generate(),
      url: @url,
      content_type: "text/plain"
    )
  end

  describe "the limits" do
    test "are 50 GB of body files, 5 GB of documents and of simulation copies, 5 GB free" do
      gb = 1_073_741_824
      ScopedEnv.put_test_override(:storage_limits, [])

      assert StorageLimits.default_max_bytes(:recorded_files) == 50 * gb
      assert StorageLimits.default_max_bytes(:documents) == 5 * gb
      assert StorageLimits.default_max_bytes(:simulation_copies) == 5 * gb
      assert StorageLimits.documents_per_subject() == 200
      assert StorageLimits.min_free_disk_bytes() == 5 * gb
      assert StorageLimits.said(50 * gb) == "50 GB"
      assert StorageLimits.said(gb + div(gb, 2)) == "1.5 GB"
    end

    test "a tenant's own replaces the installation's, and 0 is none", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 10)
      assert StorageLimits.max_bytes(tenant.id, :recorded_files) == 10
      assert StorageUsage.claim(tenant.id, 11) == {:error, :tenant_full}

      {:ok, tenant} =
        Ash.update(tenant, %{recorded_files_max_bytes: 0},
          action: :update_storage_limits,
          authorize?: false
        )

      Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      assert StorageLimits.max_bytes(tenant.id, :recorded_files) == 0
      assert StorageUsage.claim(tenant.id, 11) == :ok
    end

    test "are a super admin's to set, not the tenant admin's", %{tenant: tenant} do
      admin = create_user(%{current_tenant_id: tenant.id})
      super_admin = create_user(%{is_super_admin: true})
      Alternera.Licensing.put_test_override(:features, %{super_admin_bypass: true})

      for field <- [
            :recorded_files_max_bytes,
            :documents_max_bytes,
            :simulation_copies_max_bytes
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Ash.update(tenant, %{field => 0}, action: :update_storage_limits, actor: admin)

        assert {:ok, updated} =
                 Ash.update(tenant, %{field => 0},
                   action: :update_storage_limits,
                   actor: super_admin
                 )

        assert Map.get(updated, field) == 0
      end
    end
  end

  describe "a recorded body" do
    test "is a file while there is room, and its start once there is none", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 150 * @kib)

      assert {:ok, %{storage_type: :file, is_truncated: false}} = store(tenant, body(100))
      assert StorageUsage.used(tenant.id) == 100 * @kib

      assert {:ok, %{storage_type: :inline_text, is_truncated: true} = cut} =
               store(tenant, body(100))

      assert cut.size == 100 * @kib
      assert byte_size(cut.content) == BodyStorage.inline_threshold()
      assert StorageUsage.used(tenant.id) == 100 * @kib
    end

    test "is cut in every tenant while the disk is low", %{tenant: tenant} do
      disk_low()
      assert StorageUsage.disk_low?()
      assert {:ok, %{storage_type: :inline_text, is_truncated: true}} = store(tenant, body(100))
      assert BodyStorage.overflow_strategy_for(@url, tenant.id) == :truncate
      # What the settings say is asked apart, for the reason shown.
      assert BodyStorage.recording_strategy_for(@url, tenant.id, nil) == :spill_to_file
    end

    test "of unknown length stops where the limit is, with its whole size", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 150 * @kib)

      tee = Enum.reduce(1..5, tee(tenant), fn _n, tee -> BodyTee.capture(tee, body(40)) end)

      assert {:file_truncated, path, size} = BodyTee.finalize(tee)
      assert size == 200 * @kib
      written = File.stat!(path).size
      assert written <= 150 * @kib and written >= 110 * @kib
      assert StorageUsage.used(tenant.id) == written
    end

    test "is cut from the start when less than a spill's first bytes are left", %{
      tenant: tenant
    } do
      limits(recorded_files_max_bytes: 150 * @kib)
      StorageUsage.add(tenant.id, 130 * @kib)
      assert BodyStorage.overflow_strategy_for(@url, tenant.id) == :truncate
    end

    test "that has no room to spill keeps its start in memory", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 10)
      tee = tee(tenant) |> BodyTee.capture(body(40)) |> BodyTee.capture(body(40))

      assert {:inline, start, size, true} = BodyTee.finalize(tee)
      assert byte_size(start) == BodyStorage.inline_threshold()
      assert size == 80 * @kib
      assert StorageUsage.used(tenant.id) == 0
    end

    test "gives its bytes back when it is not kept", %{tenant: tenant} do
      tee = tee(tenant) |> BodyTee.capture(body(80))
      assert StorageUsage.used(tenant.id) == 80 * @kib
      BodyTee.discard(tee)
      assert StorageUsage.used(tenant.id) == 0

      capped =
        [
          on_overflow: :spill_to_file,
          tenant_id: tenant.id,
          record_id: Ecto.UUID.generate(),
          url: @url,
          max_size: 70 * @kib
        ]
        |> BodyTee.init()
        |> BodyTee.capture(body(80))
        |> BodyTee.capture(body(80))

      assert StorageUsage.used(tenant.id) == 70 * @kib
      BodyTee.discard(capped)
      assert StorageUsage.used(tenant.id) == 0
    end

    test "staged and then stored again counts once", %{tenant: tenant} do
      tee = tee(tenant) |> BodyTee.capture(body(80))
      assert {:file, path, _size} = BodyTee.finalize(tee)
      assert :ok = BodyStorage.remove_counted(path)
      assert StorageUsage.used(tenant.id) == 0
    end

    test "a pipeline rewrote says that the storage is full", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 10)

      assert %{"request" => %{"truncated" => true, "reason" => "storage_full"} = entry} =
               RewrittenBodies.store(
                 %{request: %{body: body(100), content_type: "text/plain"}},
                 Ecto.UUID.generate(),
                 tenant.id,
                 @url
               )

      assert entry["size"] == 100 * @kib
    end

    test "a pipeline rewrote, small and binary, is kept in the row when full", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 10)
      small = :binary.copy(<<0, 255, 159>>, 1_000)
      id = Ecto.UUID.generate()

      spool =
        BodySpool.open(exchange_id: id, side: :request, threshold: @kib, tenant_id: tenant.id)

      {:ok, spool} = BodySpool.feed(spool, small)
      {:ok, {:file, path, _size} = held} = BodySpool.to_body(spool)

      for body <- [small, held] do
        assert %{"request" => %{"storage_type" => "inline_binary", "base64" => data} = entry} =
                 RewrittenBodies.store(
                   %{request: %{body: body, content_type: "application/octet-stream"}},
                   id,
                   tenant.id,
                   @url
                 )

        assert Base.decode64!(data) == small
        refute entry["truncated"]
      end

      refute File.exists?(path)
      assert StorageUsage.used(tenant.id) == 0
    end

    test "a step's file is not counted, nor stopped by the limit", %{tenant: tenant} do
      limits(recorded_files_max_bytes: 10)

      spool =
        BodySpool.open(
          exchange_id: Ecto.UUID.generate(),
          side: :request,
          threshold: @kib,
          tenant_id: tenant.id
        )

      assert {:ok, spool} = BodySpool.feed(spool, body(100))
      assert {:ok, {:file, _path, size}} = BodySpool.to_body(spool)
      assert size == 100 * @kib
      assert StorageUsage.used(tenant.id) == 0
      BodySpool.discard(spool)
    end
  end

  describe "a mock's body file" do
    defp create_mock(tenant, attrs) do
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Mock #{System.unique_integer([:positive])}",
            type: :mock,
            status_code: 200,
            conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
          },
          attrs
        ),
        authorize?: false
      )
      |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "made from a recording takes no space, and outlives it", %{tenant: tenant} do
      {:ok, %{file_path: recorded}} = store(tenant, body(100))
      attrs = %{response_body_file_path: recorded, response_storage_type: :file}
      {:ok, first} = create_mock(tenant, attrs)
      {:ok, second} = create_mock(tenant, attrs)

      paths = [recorded, first.response_body_file_path, second.response_body_file_path]
      assert length(Enum.uniq(paths)) == 3
      assert paths |> Enum.map(&File.stat!(&1).inode) |> Enum.uniq() |> length() == 1
      assert StorageUsage.measure(tenant.id) == 100 * @kib

      File.rm!(recorded)
      assert File.read!(first.response_body_file_path) == body(100)
      assert StorageUsage.measure(tenant.id) == 100 * @kib
    end

    test "over the tenant's limit is refused, named on the field", %{tenant: tenant} do
      {:ok, %{file_path: recorded}} = store(tenant, body(100))
      limits(recorded_files_max_bytes: 150 * @kib)

      assert {:error, error} =
               create_mock(tenant, %{
                 response_body_file_path: recorded,
                 response_storage_type: :file
               })

      assert Exception.message(error) =~ "response_body_file_path"
      assert Exception.message(error) =~ "150 KB in all"

      assert {:error, error} = create_mock(tenant, %{response_text_body: body(100)})
      assert Exception.message(error) =~ "150 KB in all"
      assert StorageUsage.measure(tenant.id) == 100 * @kib
    end
  end

  describe "a mock that is not saved" do
    defp mock_files(tenant) do
      case File.ls(Path.join(BodyStorage.storage_root(), tenant.id)) do
        {:ok, names} -> names
        {:error, :enoent} -> []
      end
    end

    test "leaves no body file: refused or rolled back", %{tenant: tenant} do
      {:ok, %{file_path: recorded}} = store(tenant, body(100))

      for attrs <- [
            %{response_text_body: body(100)},
            %{response_body_file_path: recorded, response_storage_type: :file}
          ] do
        # A validation.
        assert {:error, _} = create_mock(tenant, Map.put(attrs, :status_code, 9_999))

        # A policy: a viewer writes no tests.
        viewer = create_user()
        create_membership(viewer, tenant, "log_viewer")

        assert {:error, %Ash.Error.Forbidden{}} =
                 TestResource
                 |> Ash.Changeset.for_create(
                   :create,
                   Map.merge(attrs, %{
                     tenant_id: tenant.id,
                     name: "Mock",
                     type: :mock,
                     status_code: 200
                   }),
                   actor: viewer
                 )
                 |> Ash.create(actor: viewer, tenant: tenant.id)

        # The row's own write.
        assert {:error, _} =
                 TestResource
                 |> Ash.Changeset.for_create(
                   :create,
                   Map.merge(attrs, %{
                     tenant_id: tenant.id,
                     name: "Mock",
                     type: :mock,
                     status_code: 200
                   }),
                   authorize?: false
                 )
                 |> Ash.Changeset.after_action(fn _changeset, _record -> {:error, "no"} end)
                 |> Ash.create(authorize?: false, tenant: tenant.id)

        assert mock_files(tenant) == []
      end
    end
  end

  describe "the count" do
    test "is corrected by measuring, however many measure at once", %{tenant: tenant} do
      {:ok, %{file_path: path}} = store(tenant, body(100))
      StorageUsage.add(tenant.id, 5_000)
      assert StorageUsage.used(tenant.id) == 100 * @kib + 5_000

      1..8
      |> Task.async_stream(fn _n -> StorageUsage.measure(tenant.id) end)
      |> Enum.each(fn {:ok, used} -> assert used == 100 * @kib end)

      File.rm!(path)
      assert StorageUsage.measure(tenant.id) == 0
    end

    test "leaves out held bodies and cached answers", %{tenant: tenant} do
      dir = BodyStorage.date_dir(tenant.id, Date.utc_today())
      cache = Path.join([BodyStorage.storage_root(), "tenants", tenant.id, "cache"])
      Enum.each([dir, cache], &File.mkdir_p!/1)

      File.write!(Path.join(dir, "#{Ecto.UUID.generate()}-held-request_orders.txt"), body(1))
      File.write!(Path.join(cache, "1.body"), body(1))
      assert StorageUsage.measure(tenant.id) == 0

      File.write!(Path.join(dir, "#{Ecto.UUID.generate()}-request_orders.txt"), body(1))
      assert StorageUsage.measure(tenant.id) == @kib
    end

    test "follows the deletion of the tenant's stored bodies", %{tenant: tenant} do
      {:ok, _stored} = store(tenant, body(100))
      assert :ok = BodyStorage.cleanup_tenant_files(tenant.id)
      assert StorageUsage.used(tenant.id) == 0
    end

    test "the disk's free space is read" do
      assert {:ok, bytes} = BodyStorage.free_bytes()
      assert bytes > 0
      refute StorageUsage.disk_low?()
    end
  end
end
