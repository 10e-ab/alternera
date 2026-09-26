defmodule ReactiveProxy.Testing.BodyFilePathContainmentTest do
  @moduledoc """
  `Testing.Test.{request,response}_body_file_path` are in the resource's
  `accept` list (AutoMockCreator copies them off an exchange), so they are
  settable over JSON:API, MCP and the editor form. The readers hand the value
  to `File.read/1` or stream it back as the mock's response body, which made an
  unconstrained path an authenticated arbitrary-file-read: a tenant could point
  a mock at another tenant's private key and fetch it through the proxy.

  Paths must therefore stay inside the configured body storage directory, both
  at write time (validation) and at read time (BodyStorage + TestExecutor).
  """

  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.Testing.Test, as: TestResource
  alias ReactiveProxy.Testing.TestExecutor

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp create_mock(tenant, extra) do
    TestResource
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "GET https://api.example.com/x",
          type: :mock,
          status_code: 200
        },
        extra
      )
    )
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  # Write an out-of-root path straight to the row, the way a record predating
  # the validation (or a writer that skips the resource) would.
  defp store_escaping_path(mock, path) do
    ReactiveProxy.Repo.query!(
      """
      UPDATE tests
         SET response_storage_type = 'file',
             response_body_file_path = $1,
             response_text_body = NULL
       WHERE id = $2
      """,
      [path, Ecto.UUID.dump!(mock.id)]
    )
  end

  describe "write-time validation" do
    test "rejects a response body path outside the storage root", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create_mock(tenant, %{response_body_file_path: "/etc/passwd"})

      assert Enum.any?(error.errors, &(&1.field == :response_body_file_path))
    end

    test "rejects a traversal escape from the storage root", %{tenant: tenant} do
      escape = Path.join(BodyStorage.storage_root(), "../../etc/passwd")

      assert {:error, %Ash.Error.Invalid{}} =
               create_mock(tenant, %{response_body_file_path: escape})
    end

    test "rejects a request body path outside the storage root", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               create_mock(tenant, %{request_body_file_path: "/etc/passwd"})

      assert Enum.any?(error.errors, &(&1.field == :request_body_file_path))
    end

    test "accepts a path inside the storage root", %{tenant: tenant} do
      inside = Path.join([BodyStorage.storage_root(), tenant.id, "body.dat"])

      assert {:ok, mock} = create_mock(tenant, %{response_body_file_path: inside})
      assert mock.response_body_file_path == inside
    end

    test "rejects another tenant's body file", %{tenant: tenant} do
      other = Ecto.UUID.generate()
      root = BodyStorage.storage_root()

      for path <- [
            Path.join([root, "tenants", other, "2026/09/26/x_api.json"]),
            Path.join([root, other, "mock_response_1_abc.bin"]),
            Path.join([root, tenant.id, "../", other, "mock_response_1_abc.bin"]),
            Path.join([root, "tenants", "system", "2026/09/26/x_api.json"])
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 create_mock(tenant, %{response_body_file_path: path}),
               path

        assert Enum.any?(error.errors, &(&1.field == :response_body_file_path))
      end
    end

    test "accepts the tenant's own recorded body file", %{tenant: tenant} do
      own = Path.join([BodyStorage.storage_root(), "tenants", tenant.id, "2026/09/26/x.json"])

      assert {:ok, _mock} = create_mock(tenant, %{request_body_file_path: own})
    end

    test "a row that already holds a bad path stays editable", %{tenant: tenant} do
      {:ok, mock} = create_mock(tenant, %{response_text_body: "inline"})
      store_escaping_path(mock, "/etc/passwd")

      stale = Ash.get!(TestResource, mock.id, authorize?: false, tenant: tenant.id)

      # An edit that does not touch the path must not re-trip on the stored
      # value, or the record could never be renamed or repaired through Ash.
      assert {:ok, renamed} =
               stale
               |> Ash.Changeset.for_update(:update, %{name: "renamed"},
                 tenant: tenant.id,
                 authorize?: false
               )
               |> Ash.update(tenant: tenant.id)

      assert renamed.name == "renamed"

      # ...and writing a good path over the bad one repairs it.
      good = Path.join([BodyStorage.storage_root(), tenant.id, "body.dat"])

      assert {:ok, repaired} =
               renamed
               |> Ash.Changeset.for_update(:update, %{response_body_file_path: good},
                 tenant: tenant.id,
                 authorize?: false
               )
               |> Ash.update(tenant: tenant.id)

      assert repaired.response_body_file_path == good
    end
  end

  describe "read-time containment" do
    test "within_storage_root?/1 distinguishes inside from outside" do
      assert BodyStorage.within_storage_root?(Path.join(BodyStorage.storage_root(), "a/b.dat"))
      refute BodyStorage.within_storage_root?("/etc/passwd")
      refute BodyStorage.within_storage_root?(BodyStorage.storage_root() <> "/../secret")
      refute BodyStorage.within_storage_root?(nil)
    end

    test "within_tenant_storage?/2 accepts only the tenant's own directories" do
      root = BodyStorage.storage_root()
      tenant_id = Ecto.UUID.generate()

      assert BodyStorage.within_tenant_storage?(Path.join([root, tenant_id, "m.bin"]), tenant_id)

      assert BodyStorage.within_tenant_storage?(
               Path.join([root, "tenants", tenant_id, "2026/01/01/b.dat"]),
               tenant_id
             )

      refute BodyStorage.within_tenant_storage?(
               Path.join([root, Ecto.UUID.generate(), "m.bin"]),
               tenant_id
             )

      refute BodyStorage.within_tenant_storage?(Path.join(root, tenant_id), tenant_id)
      refute BodyStorage.within_tenant_storage?(Path.join(root, "m.bin"), tenant_id)
      refute BodyStorage.within_tenant_storage?(Path.join([root, "x", "m.bin"]), "x")
      refute BodyStorage.within_tenant_storage?(Path.join([root, tenant_id, "m.bin"]), nil)
    end

    test "retrieve_body refuses a file outside the storage root" do
      outside = Path.join(System.tmp_dir!(), "containment_#{System.unique_integer([:positive])}")
      File.write!(outside, "secret")
      on_exit(fn -> File.rm(outside) end)

      assert {:error, :path_outside_storage_root} =
               BodyStorage.retrieve_body(%{storage_type: :file, file_path: outside})

      assert File.read!(outside) == "secret"
    end

    test "delete_body refuses a file outside the storage root" do
      outside = Path.join(System.tmp_dir!(), "containment_#{System.unique_integer([:positive])}")
      File.write!(outside, "secret")
      on_exit(fn -> File.rm(outside) end)

      assert {:error, :path_outside_storage_root} =
               BodyStorage.delete_body(%{storage_type: :file, file_path: outside})

      assert File.exists?(outside)
    end

    test "search body extraction refuses a file outside the storage root", %{tenant: tenant} do
      outside = Path.join(System.tmp_dir!(), "containment_#{System.unique_integer([:positive])}")
      File.write!(outside, "secret")
      on_exit(fn -> File.rm(outside) end)

      record = %{
        storage_type: :file,
        body_file_path: outside,
        content_type: "text/plain",
        text_body: nil
      }

      assert ReactiveProxy.DataMasker.get_body_for_search(record, tenant.id) == ""
    end

    test "a mock whose stored path escapes the root serves an empty body", %{tenant: tenant} do
      outside = Path.join(System.tmp_dir!(), "containment_#{System.unique_integer([:positive])}")
      File.write!(outside, "secret")
      on_exit(fn -> File.rm(outside) end)

      {:ok, mock} = create_mock(tenant, %{response_text_body: "inline"})
      store_escaping_path(mock, outside)

      assert {:ok, response} = TestExecutor.get_test_response(mock.id, tenant.id)
      refute response.body == "secret"
      assert response.body == ""
    end

    # A row written before the write-time tenant check: inside the root but
    # in another tenant's storage. The compiled mock has no tenant, so the
    # serving tenant is what it is checked against.
    test "a mock whose stored path is another tenant's serves an empty body", %{tenant: tenant} do
      other_dir = Path.join(BodyStorage.storage_root(), Ecto.UUID.generate())
      File.mkdir_p!(other_dir)
      on_exit(fn -> File.rm_rf(other_dir) end)

      foreign = Path.join(other_dir, "mock_response_1_abc.bin")
      File.write!(foreign, "other tenant's secret")

      {:ok, mock} = create_mock(tenant, %{response_text_body: "inline"})
      store_escaping_path(mock, foreign)

      assert {:ok, response} = TestExecutor.get_test_response(mock.id, tenant.id)
      assert response.body == ""

      # The tenant's own file still serves.
      own_dir = Path.join(BodyStorage.storage_root(), tenant.id)
      File.mkdir_p!(own_dir)
      own = Path.join(own_dir, "mock_response_2_def.bin")
      File.write!(own, "own body")
      on_exit(fn -> File.rm(own) end)
      store_escaping_path(mock, own)

      assert {:ok, %{body: {:stream_file, ^own, _size}}} =
               TestExecutor.get_test_response(mock.id, tenant.id)
    end
  end
end
