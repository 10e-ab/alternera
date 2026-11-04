defmodule AlterneraProxy.ExportImport.AccessUserNameTest do
  @moduledoc """
  An access block exports its proxy users' display names
  (`access_proxy_user_names`, id to name) next to `access_proxy_users`.
  An import into another tenant lets in that tenant's user of the same
  name; a name it has none or several of keeps the exported id, which
  lets no one in, and the preview warns.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.{Exporter, Importer}
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, true))
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp user(tenant, name), do: TestHelpers.create_proxy_user(tenant, %{display_name: name})

  defp create_pipeline(tenant, users) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Billing",
      host_pattern: "billing.callee.invalid",
      before: [],
      implementation: [%{"id" => "go", "plugin" => "continue", "settings" => %{}}],
      after: [],
      access_proxy_users: Enum.map(users, & &1.id)
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp exported_yaml(tenant, users),
    do: tenant |> create_pipeline(users) |> Exporter.export_pipeline() |> Exporter.to_yaml()

  defp imported_users(tenant) do
    assert [%{access_proxy_users: ids}] =
             Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

    Enum.map(ids, &to_string/1)
  end

  test "the export names the block's proxy users", %{source: s} do
    billing = user(s, "billing-service")
    exported = s |> create_pipeline([billing]) |> Exporter.export_pipeline()

    assert exported["access_proxy_users"] == [billing.id]
    assert exported["access_proxy_user_names"] == %{billing.id => "billing-service"}
  end

  test "a release's export names them too", %{source: s} do
    billing = user(s, "billing-service")
    pipeline = create_pipeline(s, [billing])

    exported = Exporter.export_pipeline(pipeline, %{}, Exporter.proxy_user_names(s.id))
    assert exported["access_proxy_user_names"] == %{billing.id => "billing-service"}
  end

  test "an import into another tenant lets in its user of the same name",
       %{source: s, target: t} do
    yaml = exported_yaml(s, [user(s, "billing-service")])
    local = user(t, "billing-service")

    assert {:ok, %{warnings: warnings}} = Importer.validate(yaml, t.id)
    refute Enum.any?(warnings, &(&1 =~ "lets in proxy user"))

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert imported_users(t) == [local.id]
  end

  test "a name the tenant has none or several of keeps the id, with a warning",
       %{source: s, target: t} do
    missing = user(s, "billing-service")
    shared = user(s, "shared")
    yaml = exported_yaml(s, [missing, shared])
    user(t, "shared")
    user(t, "shared")

    assert {:ok, %{warnings: warnings}} = Importer.validate(yaml, t.id)

    assert Enum.any?(
             warnings,
             &(&1 =~ ~s(lets in proxy user "billing-service", who is not found here))
           )

    assert Enum.any?(warnings, &(&1 =~ ~s(lets in proxy user "shared")))

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert imported_users(t) == [missing.id, shared.id]
  end

  test "an id the tenant has is kept, whatever the file names it", %{target: t} do
    kept = user(t, "old-name")
    user(t, "billing-service")

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 7,
        "resource_type" => "pipeline",
        "name" => "Billing",
        "host_pattern" => "billing.callee.invalid",
        "before" => [],
        "implementation" => [%{"id" => "go", "plugin" => "continue", "configuration" => %{}}],
        "after" => [],
        "on_error" => [],
        "access_proxy_users" => [kept.id],
        "access_proxy_user_names" => %{kept.id => "billing-service"}
      })

    assert {:ok, %{warnings: warnings}} = Importer.validate(yaml, t.id)
    refute Enum.any?(warnings, &(&1 =~ "lets in proxy user"))

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert imported_users(t) == [kept.id]
  end
end
