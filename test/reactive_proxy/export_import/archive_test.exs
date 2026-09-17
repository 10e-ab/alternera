defmodule ReactiveProxy.ExportImport.ArchiveTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.ExportImport.Archive
  alias ReactiveProxy.RoutingRules.RoutingRule
  alias ReactiveProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  describe "create_archive/4" do
    test "produces valid ZIP with correct folder structure", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      {:ok, rule} = create_rule_resource(tenant, user)

      assert {:ok, zip_binary} = Archive.create_archive([test], [rule], tenant)
      assert is_binary(zip_binary)

      # Extract and verify structure
      assert {:ok, contents} = Archive.extract_archive(zip_binary)
      assert contents.meta != nil
      assert contents.settings != nil
      assert length(contents.rules) == 1
      assert length(contents.tests) == 1
    end

    test "meta.yaml contains format_version and resource counts", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test1} = create_test_resource(tenant, user)
      {:ok, test2} = create_test_resource(tenant, user)
      {:ok, rule} = create_rule_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test1, test2], [rule], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.meta["format_version"] == 1
      assert contents.meta["source_tenant"] == tenant.name
      assert contents.meta["resource_counts"]["tests"] == 2
      assert contents.meta["resource_counts"]["rules"] == 1
      assert contents.meta["resource_counts"]["settings"] == 1
      assert contents.meta["exported_at"] != nil
    end

    test "resources whose names sanitise alike get distinct entries", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test1} = create_test_resource(tenant, user, %{name: "Foo Bar"})
      {:ok, test2} = create_test_resource(tenant, user, %{name: "foo_bar"})
      {:ok, rule1} = create_rule_resource(tenant, user, %{name: "Rule One"})
      {:ok, rule2} = create_rule_resource(tenant, user, %{name: "rule one"})

      {:ok, zip_binary} = Archive.create_archive([test1, test2], [rule1, rule2], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert length(contents.tests) == 2
      assert length(contents.rules) == 2

      {:ok, entries} = :zip.unzip(zip_binary, [:memory])
      names = Enum.map(entries, fn {name, _} -> to_string(name) end)
      assert "tests/mocks/foo_bar.yaml" in names
      assert "tests/mocks/foo_bar-2.yaml" in names
      assert "rules/rule_one.yaml" in names
      assert "rules/rule_one-2.yaml" in names
    end

    test "settings.yaml contains tenant settings", %{tenant: tenant} do
      {:ok, zip_binary} = Archive.create_archive([], [], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.settings["format_version"] == 1
      assert contents.settings["resource_type"] == "tenant_settings"
      assert is_map(contents.settings["recording"])
      assert is_map(contents.settings["protocol"])
    end

    test "leaves settings.yaml out on request and counts it as absent", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test} = create_test_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test], [], tenant, include_settings: false)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.settings == nil
      assert contents.meta["resource_counts"]["settings"] == 0
      assert contents.meta["resource_counts"]["tests"] == 1
      assert length(contents.tests) == 1
    end

    test "handles empty tests and rules", %{tenant: tenant} do
      assert {:ok, zip_binary} = Archive.create_archive([], [], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert contents.tests == []
      assert contents.rules == []
      assert contents.meta["resource_counts"]["tests"] == 0
      assert contents.meta["resource_counts"]["rules"] == 0
    end
  end

  describe "extract_archive/1" do
    test "parses ZIP and returns structured contents", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      {:ok, rule} = create_rule_resource(tenant, user)

      {:ok, zip_binary} = Archive.create_archive([test], [rule], tenant)
      {:ok, contents} = Archive.extract_archive(zip_binary)

      assert is_map(contents.meta)
      assert is_map(contents.settings)
      assert is_list(contents.rules)
      assert is_list(contents.tests)
      assert is_map(contents.bodies)
    end

    test "returns error for invalid ZIP",
      do: assert({:error, _} = Archive.extract_archive("not a zip"))
  end

  describe "round-trip" do
    test "create → extract preserves all data", %{tenant: tenant, user: user} do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          name: "Login Mock",
          status_code: 200,
          response_text_body: ~s({"token": "abc"}),
          response_content_type: "application/json"
        })

      {:ok, rule} =
        create_rule_resource(tenant, user, %{
          name: "API Redirect",
          conditions: [%{"type" => "path", "value" => "/api"}]
        })

      {:ok, zip} = Archive.create_archive([test], [rule], tenant)
      {:ok, contents} = Archive.extract_archive(zip)

      [exported_test] = contents.tests
      assert exported_test["name"] == "Login Mock"
      assert exported_test["response"]["status_code"] == 200
      assert exported_test["response"]["body"] == ~s({"token": "abc"})

      [exported_rule] = contents.rules
      assert exported_rule["name"] == "API Redirect"
      assert exported_rule["conditions"] == [%{"type" => "path", "value" => "/api"}]
    end
  end

  # Helpers

  defp create_test_resource(tenant, user, attrs \\ %{}) do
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

  defp create_rule_resource(tenant, user, attrs \\ %{}) do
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
