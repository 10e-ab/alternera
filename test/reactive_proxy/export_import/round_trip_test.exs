defmodule ReactiveProxy.ExportImport.RoundTripTest do
  use ReactiveProxy.DataCase, async: true

  import ReactiveProxy.TestHelpers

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
          response_content_encoding: "gzip",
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
      assert imported.response_content_encoding == "gzip"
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

    test "large response body round-trips via body_ref", %{
      source: source,
      target: target,
      user: user
    } do
      large_body = String.duplicate("payload-", 10_000)

      {:ok, test1} =
        create_test_resource(source, user, %{
          name: "Large Body Test",
          status_code: 200,
          response_text_body: large_body,
          response_content_type: "text/plain"
        })

      {:ok, zip} = Archive.create_archive([test1], [], source)

      # Preview against the source tenant itself: the resolved body must diff clean
      assert {:ok, preview} = Importer.validate(zip, source.id)
      assert preview.summary.tests.update == 0
      assert preview.summary.tests.skip == 1

      # Import into the empty target preserves the full body, not the ref map
      assert {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.tests.created == 1

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Large Body Test"))

      # The resource offloads >64KB bodies to disk on create, so read storage-aware
      assert Exporter.effective_response_body(imported) == large_body
    end

    test "large request body round-trips via body_ref", %{
      source: source,
      target: target,
      user: user
    } do
      large_body = String.duplicate("request-payload-", 5_000)

      {:ok, test1} =
        create_test_resource(source, user, %{
          name: "Large Request Body Test",
          status_code: 200,
          request_text_body: large_body,
          request_content_type: "application/json"
        })

      {:ok, zip} = Archive.create_archive([test1], [], source)

      assert {:ok, preview} = Importer.validate(zip, source.id)
      assert preview.summary.tests.update == 0
      assert preview.summary.tests.skip == 1

      assert {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.tests.created == 1

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Large Request Body Test"))

      assert Exporter.effective_request_body(imported) == large_body
      assert imported.request_storage_type == :inline_text
    end

    test "binary response body round-trips via body_ref", %{
      source: source,
      target: target,
      user: user
    } do
      binary_body = :binary.copy(<<0, 255, 42, 159>>, 100)
      refute String.valid?(binary_body)

      {:ok, test1} =
        create_test_resource(source, user, %{
          name: "Binary Body Test",
          status_code: 200,
          response_binary_body: binary_body,
          response_content_type: "application/octet-stream"
        })

      {:ok, zip} = Archive.create_archive([test1], [], source)

      # Self-import previews clean
      assert {:ok, preview} = Importer.validate(zip, source.id)
      assert preview.summary.tests.update == 0
      assert preview.summary.tests.skip == 1

      assert {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.tests.created == 1

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Binary Body Test"))

      assert imported.response_binary_body == binary_body
      assert imported.response_storage_type == :inline_binary
    end

    test "changed binary body previews as a summary, not a content diff", %{
      source: source,
      user: user
    } do
      {:ok, test1} =
        create_test_resource(source, user, %{
          name: "Binary Diff Test",
          status_code: 200,
          response_binary_body: :binary.copy(<<0, 255, 1>>, 50)
        })

      {:ok, zip} = Archive.create_archive([test1], [], source)

      # Change the record after export so the preview must flag the body
      test1
      |> Ash.Changeset.for_update(
        :update,
        %{response_binary_body: :binary.copy(<<7, 254, 9>>, 60)},
        tenant: source.id,
        authorize?: false
      )
      |> Ash.update!(tenant: source.id)

      assert {:ok, preview} = Importer.validate(zip, source.id)
      assert preview.summary.tests.update == 1

      assert [%{diff: %{"body" => %{from: from, to: to}}}] = preview.changes
      assert from =~ "binary body (180 bytes"
      assert to =~ "binary body (150 bytes"
    end

    test "stamped storage type wins over stale inline text on export", %{
      source: source,
      user: user
    } do
      file_content = "the file content the executor actually serves"

      # Body files must live under the storage root — paths outside it are
      # rejected at write time and refused at read time.
      path =
        Path.join(
          ReactiveProxy.BodyStorage.storage_root(),
          "rt_body_#{System.unique_integer([:positive])}.txt"
        )

      File.mkdir_p!(Path.dirname(path))
      File.write!(path, file_content)
      on_exit(fn -> File.rm(path) end)

      {:ok, test1} =
        create_test_resource(source, user, %{
          name: "Mixed Storage Test",
          status_code: 200,
          response_text_body: "stale inline text"
        })

      # Flip to file storage; the hook stamps :file but leaves the inline text
      test1 =
        test1
        |> Ash.Changeset.for_update(:update, %{response_body_file_path: path},
          tenant: source.id,
          authorize?: false
        )
        |> Ash.update!(tenant: source.id)

      assert test1.response_storage_type == :file
      assert test1.response_text_body == "stale inline text"

      exported = Exporter.export_test(test1)
      assert exported["response"]["body"] == file_content
    end

    test "same-tenant re-import of duplicate-named tests is a no-op", %{
      source: source,
      user: user
    } do
      # Auto-created mocks share a URL-derived name; only id can tell them apart
      {:ok, test_a} =
        create_test_resource(source, user, %{
          name: "GET https://example.com/api",
          status_code: 200,
          labels: %{"test-seq" => "7"}
        })

      {:ok, test_b} =
        create_test_resource(source, user, %{
          name: "GET https://example.com/api",
          status_code: 200,
          labels: %{"test-seq" => "8"}
        })

      {:ok, zip} = Archive.create_archive([test_a, test_b], [], source)

      assert {:ok, preview} = Importer.validate(zip, source.id)
      assert preview.summary.tests.update == 0
      assert preview.summary.tests.create == 0
      assert preview.summary.tests.skip == 2
      assert preview.changes == []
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
