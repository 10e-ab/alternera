defmodule Alternera.Plugins.PluginFilesTest do
  @moduledoc """
  Files a user uploads into a step (`Plugins.PluginFiles`, behind
  `Plugin.Provisional.Files`): written as the uploading user under the
  pipelines' policy, kept once by digest, held to the plugin's quota, and
  a save refused when a step pins a file its tenant has not stored.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.MemberName
  alias Alternera.Pipelines.Validation
  alias Alternera.Plugin.Provisional.Files
  alias Alternera.TestHelpers

  @plugin "wasm_module"
  @json_fields Path.join(
                 Mix.Project.deps_paths()[:alternera_plugin_wasm_module],
                 "priv/examples/json_fields.wasm"
               )

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    {:ok, tenant: tenant.id, admin: admin.id}
  end

  test "a tenant admin stores a file once, by digest", %{tenant: tenant, admin: admin} do
    digest = :sha256 |> :crypto.hash("abc") |> Base.encode16(case: :lower)

    assert {:ok, %{digest: ^digest, size: 3, new?: true}} =
             Files.put(tenant, @plugin, "abc", %{"k" => 1}, uploaded_by: admin)

    assert {:ok, %{new?: false}} = Files.put(tenant, @plugin, "abc", %{}, uploaded_by: admin)

    assert {:ok, %{size: 3, meta: %{"k" => 1}, uploaded_by: uploader}} =
             Files.info(tenant, @plugin, digest)

    assert uploader == MemberName.shown(%{id: admin})
    assert {:ok, "abc"} = Files.bytes(tenant, @plugin, digest)
    assert {:ok, "abc"} = Files.any_bytes(@plugin, digest)

    other = TestHelpers.create_tenant()
    assert :not_found = Files.info(other.id, @plugin, digest)
  end

  test "a write needs a user who may edit the tenant's pipelines", %{tenant: tenant} do
    assert {:error, "no user is signed in to store the file"} =
             Files.put(tenant, @plugin, "x", %{}, uploaded_by: nil)

    outsider = TestHelpers.create_user()

    assert {:error, "you may not edit this tenant's pipelines"} =
             Files.put(tenant, @plugin, "x", %{}, uploaded_by: outsider.id)
  end

  test "a user who may not store files learns nothing of a stored one",
       %{tenant: tenant, admin: admin} do
    {:ok, _} = Files.put(tenant, @plugin, "kept", %{}, uploaded_by: admin)
    outsider = TestHelpers.create_user()

    assert {:error, "you may not edit this tenant's pipelines"} =
             Files.put(tenant, @plugin, "kept", %{}, uploaded_by: outsider.id)
  end

  test "a super admin with no membership may store a file", %{tenant: tenant} do
    Alternera.TenantDeletionFixtures.enable_super_admin_bypass!()
    super_admin = TestHelpers.create_user(%{is_super_admin: true})
    assert super_admin.is_super_admin

    assert {:ok, %{new?: true}} =
             Files.put(tenant, @plugin, "sa", %{}, uploaded_by: super_admin.id)
  end

  test "a file past the tenant's quota is refused with what is used", %{
    tenant: tenant,
    admin: admin
  } do
    assert {:ok, _} =
             Files.put(tenant, @plugin, "12345", %{}, uploaded_by: admin, max_tenant_bytes: 8)

    assert {:error, :quota, %{used: 5, limit: 8}} =
             Files.put(tenant, @plugin, "6789", %{}, uploaded_by: admin, max_tenant_bytes: 8)
  end

  test "a save is refused when a step pins a module its tenant has not stored",
       %{tenant: tenant, admin: admin} do
    bytes = File.read!(@json_fields)
    {:ok, %{digest: digest}} = Files.put(tenant, @plugin, bytes, %{}, uploaded_by: admin)

    step = %{
      "id" => "fields",
      "plugin" => "wasm_module",
      "settings" => %{
        "module" => %{"digest" => "sha256:" <> digest, "name" => "json_fields.wasm"},
        "source" => ~s({"out": "in"})
      }
    }

    attrs = %{name: "p", host_pattern: "api.example.com", implementation: [step]}

    ok = Validation.validate(attrs, tenant_id: tenant)
    assert ok.valid, inspect(ok.errors)

    other = TestHelpers.create_tenant()
    result = Validation.validate(attrs, tenant_id: other.id)
    refute result.valid

    assert Enum.any?(
             result.errors,
             &(&1.message =~ "is not stored for this tenant; upload it into the step")
           )
  end
end
