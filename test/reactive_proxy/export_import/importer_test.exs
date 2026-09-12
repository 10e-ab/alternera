defmodule ReactiveProxy.ExportImport.ImporterTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.ExportImport.{Exporter, Importer}
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, is_super_admin: true})
    %{tenant: tenant, user: user}
  end

  describe "validate/3 - YAML input" do
    test "validates a valid test YAML", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "New Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      assert preview.valid == true
      assert preview.format_version == 1
      assert preview.summary.tests.create == 1
    end

    test "rejects unsupported format version", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 99,
          "resource_type" => "test",
          "name" => "Test"
        })

      assert {:error, errors} = Importer.validate(yaml, tenant.id)
      assert Enum.any?(errors, &String.contains?(&1, "Unsupported"))
    end

    test "handles non-map YAML gracefully", %{tenant: tenant} do
      # YamlElixir parses scalar YAML as strings, not maps
      # Our importer should handle this without crashing
      assert {:ok, preview} = Importer.validate("just a string", tenant.id)
      assert preview.summary.tests.create == 0
    end

    test "detects existing test as update", %{tenant: tenant, user: user} do
      {:ok, _test} = create_test_resource(tenant, user, %{name: "Existing Test"})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Existing Test",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      assert preview.summary.tests.update == 1
      assert preview.summary.tests.create == 0
    end

    test "detects new test as create", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Brand New Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      assert preview.summary.tests.create == 1
    end
  end

  describe "apply_import/4 - create_only mode" do
    test "creates new resources, skips existing", %{tenant: tenant, user: user} do
      {:ok, _existing} = create_test_resource(tenant, user, %{name: "Existing"})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Existing",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.tests.skipped == 1
      assert results.tests.created == 0
    end

    test "creates new test when it doesn't exist", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "New Import Test",
          "type" => "mock",
          "response" => %{"status_code" => 201}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.tests.created == 1

      # Verify the test was actually created
      tests = TestResource |> Ash.read!(authorize?: false, tenant: tenant.id)
      assert Enum.any?(tests, &(&1.name == "New Import Test"))
    end
  end

  describe "apply_import/4 - update_existing mode" do
    test "creates new and updates existing resources", %{tenant: tenant, user: user} do
      {:ok, existing} = create_test_resource(tenant, user, %{name: "Update Me", status_code: 200})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Update Me",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      # Verify the update
      updated = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert updated.status_code == 404
    end
  end

  describe "id-based matching" do
    test "updates the id-matched record when names collide", %{tenant: tenant, user: user} do
      {:ok, test_a} = create_test_resource(tenant, user, %{name: "Same Name", status_code: 200})
      {:ok, test_b} = create_test_resource(tenant, user, %{name: "Same Name", status_code: 201})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => test_a.id,
          "name" => "Same Name",
          "type" => "mock",
          "response" => %{"status_code" => 418}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      updated_a = Ash.get!(TestResource, test_a.id, authorize?: false, tenant: tenant.id)
      untouched_b = Ash.get!(TestResource, test_b.id, authorize?: false, tenant: tenant.id)
      assert updated_a.status_code == 418
      assert untouched_b.status_code == 201
    end

    test "preview shows a rename when the id-matched record's name differs", %{
      tenant: tenant,
      user: user
    } do
      {:ok, existing} = create_test_resource(tenant, user, %{name: "Renamed Test"})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Original Name",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      assert preview.summary.tests.update == 1

      assert [%{diff: %{"name" => %{from: "Renamed Test", to: "Original Name"}}}] =
               preview.changes
    end

    test "falls back to name matching when the id is unknown", %{tenant: tenant, user: user} do
      {:ok, existing} =
        create_test_resource(tenant, user, %{name: "Named Test", status_code: 200})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => Ash.UUID.generate(),
          "name" => "Named Test",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      updated = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert updated.status_code == 404
    end
  end

  describe "apply_import/4 - request fields" do
    test "update applies request-side changes and flips storage to inline", %{
      tenant: tenant,
      user: user
    } do
      {:ok, existing} =
        create_test_resource(tenant, user, %{
          name: "Request Update Test",
          request_text_body: ~s({"old": true}),
          request_content_type: "application/json"
        })

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Request Update Test",
          "type" => "mock",
          "request" => %{
            "body" => ~s({"new": true}),
            "content_type" => "application/json",
            "headers" => %{"x-req" => "1"}
          },
          "response" => %{"status_code" => 200}
        })

      assert {:ok, preview} = Importer.validate(yaml, tenant.id)
      assert preview.summary.tests.update == 1
      assert [%{diff: diff}] = preview.changes
      assert diff["request_body"]
      assert diff["request_headers"]

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      updated = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert updated.request_text_body == ~s({"new": true})
      assert updated.request_headers == %{"x-req" => "1"}
      assert updated.request_storage_type == :inline_text
    end

    test "update without a request section leaves request fields untouched", %{
      tenant: tenant,
      user: user
    } do
      {:ok, existing} =
        create_test_resource(tenant, user, %{
          name: "Keep My Request",
          request_headers: %{"x-keep" => "me"},
          query_params: %{"q" => "1"}
        })

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Keep My Request",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      updated = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert updated.status_code == 404
      assert updated.request_headers == %{"x-keep" => "me"}
      assert updated.query_params == %{"q" => "1"}
    end
  end

  describe "apply_import/4 - rules" do
    test "creates a new rule from import", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "routing_rule",
          "name" => "Imported Rule",
          "host_pattern" => "api\\.example\\.com",
          "priority" => 50,
          "conditions" => [%{"type" => "path", "value" => "/api"}]
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.rules.created == 1

      rules = RoutingRule |> Ash.read!(authorize?: false, tenant: tenant.id)
      assert Enum.any?(rules, &(&1.name == "Imported Rule"))
    end

    test "drops only the unreadable configuration override and keeps the rest of the metadata",
         %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "routing_rule",
          "name" => "Mixed Overrides Rule",
          "host_pattern" => "api\\.example\\.com",
          "metadata" => %{
            "retry_policy" => "safe_methods",
            "protocol_preference" => "http3",
            "custom_key" => "kept"
          }
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.rules.created == 1

      rule =
        RoutingRule
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.find(&(&1.name == "Mixed Overrides Rule"))

      # The readable override survives in today's vocabulary, the unreadable
      # one is gone, and a key that is no override is untouched.
      assert rule.metadata == %{"retry_policy" => "safe", "custom_key" => "kept"}
    end

    test "skips existing rule in create_only mode", %{tenant: tenant, user: user} do
      {:ok, _rule} = create_rule_resource(tenant, user, %{name: "Existing Rule"})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "routing_rule",
          "name" => "Existing Rule",
          "host_pattern" => "new\\.pattern"
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.rules.skipped == 1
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
