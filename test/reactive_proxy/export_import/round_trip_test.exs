defmodule ReactiveProxy.ExportImport.RoundTripTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers
  require Ash.Query

  alias ReactiveProxy.ExportImport.{Archive, Exporter, Importer}
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test, as: TestResource

  setup do
    source_tenant = create_tenant(%{name: "Source Tenant"})
    target_tenant = create_tenant(%{name: "Target Tenant"})
    user = create_user(%{current_tenant_id: source_tenant.id, is_super_admin: true})
    create_membership(user, target_tenant, "tenant_admin")
    %{source: source_tenant, target: target_tenant, user: user}
  end

  describe "single test round-trip" do
    test "export → import preserves test fields", %{source: source, target: target, user: user} do
      {:ok, original} =
        create_test_resource(source, user, %{
          name: "RT Test",
          status_code: 201,
          response_text_body: ~s({"created": true}),
          response_content_type: "application/json",
          response_headers: %{"x-custom" => "value"},
          priority: 50,
          conditions: %{"method" => "POST"}
        })

      # Export
      yaml = original |> Exporter.export_test() |> Exporter.to_yaml()

      # Import to different tenant
      assert {:ok, results} = Importer.apply_import(yaml, target.id, :create_only)
      assert results.tests.created == 1

      # Verify
      tests = TestResource |> Ash.read!(authorize?: false, tenant: target.id)
      imported = Enum.find(tests, &(&1.name == "RT Test"))

      assert imported != nil
      assert imported.status_code == 201
      assert imported.response_text_body == ~s({"created": true})
      assert imported.response_content_type == "application/json"
      assert imported.response_headers == %{"x-custom" => "value"}
      assert imported.priority == 50
      assert imported.conditions == %{"method" => "POST"}
    end
  end

  describe "single rule round-trip" do
    test "export → import preserves rule fields", %{source: source, target: target, user: user} do
      conditions = [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]

      {:ok, original} =
        create_rule_resource(source, user, %{
          name: "RT Rule",
          host_pattern: "api\\.example\\.com",
          priority: 25,
          conditions: conditions,
          request_transformations: [
            %{"type" => "header_add", "name" => "X-Via", "value" => "proxy"}
          ]
        })

      # Export
      yaml = original |> Exporter.export_rule() |> Exporter.to_yaml()

      # Import
      assert {:ok, results} = Importer.apply_import(yaml, target.id, :create_only)
      assert results.rules.created == 1

      # Verify
      rules = RoutingRule |> Ash.read!(authorize?: false, tenant: target.id)
      imported = Enum.find(rules, &(&1.name == "RT Rule"))

      assert imported != nil
      assert imported.host_pattern == "api\\.example\\.com"
      assert imported.priority == 25
      assert imported.conditions == conditions
    end
  end

  describe "bulk archive round-trip" do
    test "export all → import to empty tenant", %{source: source, target: target, user: user} do
      {:ok, test1} = create_test_resource(source, user, %{name: "Bulk Test 1", status_code: 200})
      {:ok, test2} = create_test_resource(source, user, %{name: "Bulk Test 2", status_code: 404})
      {:ok, rule1} = create_rule_resource(source, user, %{name: "Bulk Rule 1"})

      # Export as ZIP
      {:ok, zip} = Archive.create_archive([test1, test2], [rule1], source)

      # Import
      assert {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.tests.created == 2
      assert results.rules.created == 1

      # Verify tests
      tests = TestResource |> Ash.read!(authorize?: false, tenant: target.id)
      assert length(tests) == 2
      assert Enum.any?(tests, &(&1.name == "Bulk Test 1"))
      assert Enum.any?(tests, &(&1.name == "Bulk Test 2"))

      # Verify rules
      rules = RoutingRule |> Ash.read!(authorize?: false, tenant: target.id)
      assert length(rules) == 1
      assert hd(rules).name == "Bulk Rule 1"
    end
  end

  # Helpers

  defp create_test_resource(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200
    }

    TestResource
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp create_rule_resource(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Rule #{System.unique_integer([:positive])}",
      host_pattern: "example\\.com",
      priority: 100,
      enabled: true
    }

    RoutingRule
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
