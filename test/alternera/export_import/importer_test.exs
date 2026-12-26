defmodule Alternera.ExportImport.ImporterTest do
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.{Archive, Exporter, Format, Importer}
  alias Alternera.PipelineFactory
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.Test, as: TestResource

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

      assert {:ok, preview} = Importer.validate(yaml, tenant.id, mode: :update_existing)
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

  describe "validate/3 - size of a YAML file" do
    # The parser holds some forty times a document's size in memory.
    @tag :capture_log
    test "a YAML file over 10 MB is refused without being parsed", %{tenant: tenant} do
      yaml = "format_version: 1\n# " <> String.duplicate("a", 10 * 1024 * 1024)

      assert {:error, [message]} = Importer.validate(yaml, tenant.id)
      assert message =~ "10 MB"
      assert message =~ "ZIP"

      assert {:error, [message]} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert message =~ "10 MB"
    end
  end

  describe "validate/3 - ZIP input" do
    test "a refused archive is reported with its reason, not read as YAML", %{tenant: tenant} do
      entries = for n <- 1..10_001, do: {~c"rules/r#{n}.yaml", ""}
      {:ok, {_name, zip}} = :zip.create(~c"import.zip", entries, [:memory])

      assert {:error, [message]} = Importer.validate(zip, tenant.id)
      assert message =~ "too many entries"

      assert {:error, [message]} = Importer.apply_import(zip, tenant.id, :create_only)
      assert message =~ "too many entries"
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

  describe "apply_import/4 - overwrite_all mode" do
    # The same file, two modes: a merge writes only what the file states, an
    # overwrite makes the record the file.
    setup %{tenant: tenant, user: user} do
      {:ok, existing} =
        create_test_resource(tenant, user, %{
          name: "Replace Me",
          description: "kept by a merge, dropped by an overwrite",
          priority: 5,
          labels: %{"team" => "backend"},
          request_headers: %{"x-req" => "1"},
          response_text_body: "old body",
          response_content_type: "text/plain",
          status_code: 200
        })

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Replace Me",
          "type" => "mock",
          "response" => %{"status_code" => 404}
        })

      %{existing: existing, yaml: yaml}
    end

    test "overwrite resets every field the file does not state", %{
      tenant: tenant,
      existing: existing,
      yaml: yaml
    } do
      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :overwrite_all)
      assert results.tests.updated == 1

      replaced = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert replaced.status_code == 404
      assert replaced.description == nil
      assert replaced.priority == 100
      assert replaced.labels == %{}
      assert replaced.request_headers == %{}
      assert replaced.response_content_type == nil
      assert Exporter.effective_response_body(replaced) == nil
    end

    test "merge keeps every field the file does not state", %{
      tenant: tenant,
      existing: existing,
      yaml: yaml
    } do
      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1

      merged = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert merged.status_code == 404
      assert merged.description == "kept by a merge, dropped by an overwrite"
      assert merged.priority == 5
      assert merged.labels == %{"team" => "backend"}
      assert merged.request_headers == %{"x-req" => "1"}
      assert merged.response_content_type == "text/plain"
      assert Exporter.effective_response_body(merged) == "old body"
    end

    test "overwrite clears a file-backed body the file does not carry", %{
      tenant: tenant,
      existing: existing,
      yaml: yaml
    } do
      # Over the inline threshold: the resource spills it to disk on update
      large = String.duplicate("spill-", 20_000)

      spilled =
        existing
        |> Ash.Changeset.for_update(:update, %{response_text_body: large},
          tenant: tenant.id,
          authorize?: false
        )
        |> Ash.update!(tenant: tenant.id)

      assert spilled.response_storage_type == :file
      assert File.exists?(spilled.response_body_file_path)

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(yaml, tenant.id, :overwrite_all)

      replaced = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert replaced.response_body_file_path == nil
      assert replaced.response_storage_type == nil
      assert Exporter.effective_response_body(replaced) == nil
      refute File.exists?(spilled.response_body_file_path)
    end

    test "overwrite with a new body stamps the storage type", %{
      tenant: tenant,
      existing: existing
    } do
      with_text =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Replace Me",
          "type" => "mock",
          "response" => %{"status_code" => 200, "body" => "new body"}
        })

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(with_text, tenant.id, :overwrite_all)

      replaced = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert replaced.response_text_body == "new body"
      assert replaced.response_storage_type == :inline_text

      # Text to binary: the hook would have seen the text attribute clearing
      # first and stamped :inline_text; the replace stamps the real type.
      binary = <<0, 255, 7, 9>>

      with_binary =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "id" => existing.id,
          "name" => "Replace Me",
          "type" => "mock",
          "request" => %{"body" => Base.encode64(<<1, 2, 0>>), "body_encoding" => "base64"},
          "response" => %{
            "status_code" => 200,
            "body" => Base.encode64(binary),
            "body_encoding" => "base64"
          }
        })

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(with_binary, tenant.id, :overwrite_all)

      replaced = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert replaced.response_binary_body == binary
      assert replaced.response_text_body == nil
      assert replaced.response_storage_type == :inline_binary
      assert replaced.request_binary_body == <<1, 2, 0>>
      assert replaced.request_storage_type == :inline_binary
    end

    test "overwrite replaces a pipeline, merge patches it", %{tenant: tenant, user: user} do
      {:ok, pipeline} =
        create_pipeline_resource(tenant, user, %{
          name: "Replace Pipeline",
          description: "old",
          continue: true,
          conditions: [%{"type" => "path", "value" => "/old"}],
          labels: %{"env" => "staging"}
        })

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "id" => pipeline.id,
          "name" => "Replace Pipeline",
          "host_pattern" => "^new\\.example\\.com$"
        })

      assert {:ok, %{pipelines: %{updated: 1}}} =
               Importer.apply_import(yaml, tenant.id, :update_existing)

      merged = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
      # An older document's regex spelling of one host imports as that host.
      assert merged.host_pattern == "new.example.com"
      assert merged.description == "old"
      # `continue: true` is an Implementation of Continue now; a merge keeps it.
      assert Flow.pivot_kind(merged) == :continue
      assert merged.conditions == [%{"type" => "path", "value" => "/old"}]
      assert merged.labels == %{"env" => "staging"}

      assert {:ok, %{pipelines: %{updated: 1}}} =
               Importer.apply_import(yaml, tenant.id, :overwrite_all)

      replaced = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
      assert replaced.description == nil
      # The document carries no steps: an overwrite leaves the sections of a
      # pipeline that does not continue (the old `continue: false`).
      assert Flow.pivot_kind(replaced) == :upstream
      assert replaced.conditions == []
      assert replaced.labels == %{}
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

    test "tests of one name each land on their own test, import after import", %{
      tenant: tenant,
      user: user
    } do
      target = create_tenant()

      for status <- [200, 201, 202] do
        {:ok, _} =
          create_test_resource(tenant, user, %{
            name: "GET https://example.com/a",
            status_code: status
          })
      end

      tests = fn tenant ->
        TestResource
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.filter(&(&1.name == "GET https://example.com/a"))
      end

      statuses = fn tenant -> tenant |> tests.() |> Enum.map(& &1.status_code) |> Enum.sort() end
      export = fn -> Archive.create_archive(tests.(tenant), [], tenant) end

      {:ok, zip} = export.()

      assert {:ok, %{tests: %{created: 3}}} =
               Importer.apply_import(zip, target.id, :update_existing)

      # The same file again: nothing to write, and no test is written over.
      assert {:ok, preview} = Importer.validate(zip, target.id, mode: :update_existing)
      assert preview.summary.tests == %{create: 0, update: 0, skip: 3}

      assert {:ok, %{tests: %{created: 0, updated: 0, unchanged: 3, failed: 0}}} =
               Importer.apply_import(zip, target.id, :update_existing)

      assert statuses.(target) == [200, 201, 202]

      # One of them changes at the source: that one alone is updated.
      [_first, second, _third] = Enum.sort_by(tests.(tenant), & &1.status_code)

      second
      |> Ash.Changeset.for_update(:update, %{status_code: 418}, actor: user, tenant: tenant.id)
      |> Ash.update!()

      {:ok, zip} = export.()

      assert {:ok, %{tests: %{created: 0, updated: 1, unchanged: 2, failed: 0}}} =
               Importer.apply_import(zip, target.id, :update_existing)

      assert statuses.(target) == [200, 202, 418]

      # A file with one of the three alone finds that one, not the oldest
      # of its name: an imported test keeps the time it was created at.
      third = tenant |> tests.() |> Enum.find(&(&1.status_code == 202))

      third
      |> Ash.Changeset.for_update(:update, %{status_code: 503}, actor: user, tenant: tenant.id)
      |> Ash.update!()

      {:ok, zip} = Archive.create_archive([Ash.reload!(third, authorize?: false)], [], tenant)

      assert {:ok, %{tests: %{created: 0, updated: 1, failed: 0}}} =
               Importer.apply_import(zip, target.id, :update_existing)

      assert statuses.(target) == [200, 418, 503]
    end

    test "a test without a creation time takes the oldest of its name left", %{
      tenant: tenant,
      user: user
    } do
      target = create_tenant()
      name = "GET https://example.com/b"

      [first, second] =
        for status <- [200, 201] do
          {:ok, test} = create_test_resource(tenant, user, %{name: name, status_code: status})
          test
        end

      {:ok, zip} = Archive.create_archive([first, second], [], tenant)
      assert {:ok, %{tests: %{created: 2}}} = Importer.apply_import(zip, target.id, :create_only)

      statuses = fn ->
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.filter(&(&1.name == name))
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.map(& &1.status_code)
      end

      # The second by its creation time, and a document with none (a file
      # written by hand) the one that is left: the first.
      document = fn test, status, keep? ->
        map = %{Exporter.export_test(test) | "id" => Ash.UUID.generate()}
        map = put_in(map, ["response", "status_code"], status)
        Exporter.to_yaml(if keep?, do: map, else: Map.delete(map, "created_at"))
      end

      for {yaml, expected} <- [
            {document.(second, 418, true), [200, 418]},
            {document.(second, 503, false), [503, 418]}
          ] do
        assert {:ok, %{tests: %{updated: 1, created: 0}}} =
                 Importer.apply_import(yaml, target.id, :update_existing)

        assert statuses.() == expected
      end
    end

    test "imported tests keep the order they were created in", %{tenant: tenant, user: user} do
      target = create_tenant()

      # Created "Z" first: of two mocks of one priority it is tried first.
      for name <- ["Z orders", "A fallback"] do
        {:ok, _} = create_test_resource(tenant, user, %{name: name, priority: 100})
      end

      by_creation = fn tenant ->
        TestResource
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.sort_by(& &1.inserted_at, DateTime)
        |> Enum.map(& &1.name)
      end

      {:ok, zip} =
        TestResource
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Archive.create_archive([], tenant)

      assert {:ok, %{tests: %{created: 2}}} = Importer.apply_import(zip, target.id, :create_only)
      assert by_creation.(target) == ["Z orders", "A fallback"]
      assert by_creation.(target) == by_creation.(tenant)

      # Each keeps the very time it was created at on the source.
      times = fn tenant ->
        TestResource
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Map.new(&{&1.name, &1.inserted_at})
      end

      assert times.(target) == times.(tenant)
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

      assert {:ok, preview} = Importer.validate(yaml, tenant.id, mode: :update_existing)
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

      assert {:ok, preview} = Importer.validate(yaml, tenant.id, mode: :update_existing)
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

  describe "apply_import/4 - pipelines" do
    test "creates a new pipeline from import", %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Imported Pipeline",
          "host_pattern" => "^api\\.example\\.com$",
          "priority" => 50,
          "conditions" => [%{"type" => "path", "value" => "/api"}]
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.pipelines.created == 1

      pipelines = Pipeline |> Ash.read!(authorize?: false, tenant: tenant.id)
      assert Enum.any?(pipelines, &(&1.name == "Imported Pipeline"))
    end

    test "an older document's host is upgraded to the restricted Host field",
         %{tenant: tenant} do
      port = %{"type" => "port", "operator" => "equals", "value" => 8443}
      path = %{"type" => "path", "value" => "/api"}

      for {name, host_pattern, conditions, expected_host, expected_conditions} <- [
            {"Literal regex", "^api\\.example\\.com$", [path], "api.example.com", [path]},
            {"Host and port", "api.example.com:8443", [path], "api.example.com", [path, port]},
            {"Host condition", "*",
             [%{"type" => "host", "operator" => "equals", "value" => "api.example.com"}, path],
             "api.example.com", [path]},
            {"No host", nil, [path], "*", [path]}
          ] do
        yaml =
          Exporter.to_yaml(
            %{
              "format_version" => 1,
              "resource_type" => "pipeline",
              "name" => name,
              "conditions" => conditions
            }
            |> then(&if(host_pattern, do: Map.put(&1, "host_pattern", host_pattern), else: &1))
          )

        assert {:ok, %{pipelines: %{created: 1}}} =
                 Importer.apply_import(yaml, tenant.id, :create_only),
               name

        pipeline =
          Pipeline
          |> Ash.read!(authorize?: false, tenant: tenant.id)
          |> Enum.find(&(&1.name == name))

        assert pipeline.host_pattern == expected_host, name
        assert pipeline.conditions == expected_conditions, name
      end
    end

    test "an older document's glob or regex host is refused", %{tenant: tenant} do
      for {name, host_pattern} <- [
            {"Glob", "api-*.example.com"},
            {"Regex", "^api\\d+\\.example\\.com$"}
          ] do
        yaml =
          Exporter.to_yaml(%{
            "format_version" => 1,
            "resource_type" => "pipeline",
            "name" => name,
            "host_pattern" => host_pattern
          })

        assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
        assert results.pipelines.created == 0, name
        assert results.pipelines.failed == 1, name
      end

      pipelines = Pipeline |> Ash.read!(authorize?: false, tenant: tenant.id)
      refute Enum.any?(pipelines, &(&1.name in ["Glob", "Regex"]))
    end

    test "imports a pipeline's steps, a legacy value kept for its plugin to read",
         %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Stepped Pipeline",
          "host_pattern" => "^api\\.example\\.com$",
          "steps" => [
            %{"plugin" => "configuration", "settings" => %{"retry_policy" => "safe_methods"}}
          ]
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.pipelines.created == 1

      pipeline =
        Pipeline
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.find(&(&1.name == "Stepped Pipeline"))

      # A version 1 document's flat steps land in sections, each under the
      # `continue` policy (`Format.migrate/2`), and the old sections convert
      # to Before with an Upstream Implementation (`Flow.from_legacy/2`).
      assert pipeline.before == [
               %{
                 "id" => "configuration-1",
                 "plugin" => "configuration",
                 "settings" => %{"retry_policy" => "safe_methods"},
                 "on_error" => "continue"
               }
             ]

      assert pipeline.implementation == [
               %{"id" => "upstream", "type" => "upstream"}
             ]

      assert pipeline.after == []

      assert pipeline.on_error == []
    end

    test "a version 2 document's flat steps land in their sections, each continue",
         %{tenant: tenant} do
      header = fn direction, name ->
        %{
          "plugin" => "rewrite",
          "settings" => %{
            "direction" => direction,
            "rewrites" => [%{"type" => "headers", "add" => %{name => "1"}}]
          }
        }
      end

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 2,
          "resource_type" => "pipeline",
          "name" => "Version 2 Pipeline",
          "host_pattern" => "^api\\.example\\.com$",
          "steps" => [header.("response", "X-Out"), header.("request", "X-In")]
        })

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(yaml, tenant.id, :create_only)

      pipeline =
        Pipeline
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> Enum.find(&(&1.name == "Version 2 Pipeline"))

      # The old sections convert to Before and After around an Upstream pivot.
      assert %{
               request: [%{"settings" => request, "on_error" => "continue"}],
               pivot: %{kind: :upstream},
               response: [%{"settings" => response, "on_error" => "continue"}]
             } = Flow.split(pipeline)

      assert request == %{"rewrites" => [%{"type" => "headers", "add" => %{"X-In" => "1"}}]}
      assert response == %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Out" => "1"}}]}
      assert pipeline.on_error == []
    end

    test "a step its plugin refuses fails that pipeline's import, not the file's",
         %{tenant: tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Unreadable Override",
          "host_pattern" => "^api\\.example\\.com$",
          "steps" => [
            %{"plugin" => "configuration", "settings" => %{"protocol_preference" => "http3"}}
          ]
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.pipelines.created == 0
      assert results.pipelines.failed == 1
    end

    test "skips existing pipeline in create_only mode", %{tenant: tenant, user: user} do
      {:ok, _pipeline} = create_pipeline_resource(tenant, user, %{name: "Existing Pipeline"})

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Existing Pipeline",
          "host_pattern" => "new\\.pattern"
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only)
      assert results.pipelines.skipped == 1
    end

    test "refuses a new pipeline per-record when the importing actor lacks tenant_admin, without crashing",
         %{tenant: tenant} do
      log_viewer = create_user()
      create_membership(log_viewer, tenant, "log_viewer")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Refused Pipeline",
          "host_pattern" => "^api\\.example\\.com$"
        })

      assert {:ok, results} =
               Importer.apply_import(yaml, tenant.id, :create_only, actor: log_viewer)

      assert results.pipelines.created == 0
      assert results.pipelines.failed == 1

      pipelines = Pipeline |> Ash.read!(authorize?: false, tenant: tenant.id)
      refute Enum.any?(pipelines, &(&1.name == "Refused Pipeline"))
    end

    test "refuses an update to an existing pipeline when the importing actor lacks tenant_admin, without crashing",
         %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline_resource(tenant, user, %{name: "Update Target"})
      log_viewer = create_user()
      create_membership(log_viewer, tenant, "log_viewer")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Update Target",
          "host_pattern" => "^changed\\.example\\.com$"
        })

      assert {:ok, results} =
               Importer.apply_import(yaml, tenant.id, :update_existing, actor: log_viewer)

      assert results.pipelines.updated == 0
      assert results.pipelines.failed == 1

      unchanged = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
      assert unchanged.host_pattern == pipeline.host_pattern
    end
  end

  describe "apply_import/4 - calls across imports" do
    defp pipeline_yaml(id, name, implementation) do
      Exporter.to_yaml(%{
        "format_version" => Format.current_version(),
        "resource_type" => "pipeline",
        "id" => id,
        "name" => name,
        "host_pattern" => "^calls\\.example\\.com$",
        "implementation" => implementation
      })
    end

    defp read_pipeline(tenant, name) do
      Pipeline
      |> Ash.read!(authorize?: false, tenant: tenant.id)
      |> Enum.find(&(&1.name == name))
    end

    test "a caller imported before its callee calls it once the callee is imported",
         %{tenant: tenant} do
      exported_callee = Ecto.UUID.generate()

      call = %{
        "plugin" => "call",
        "settings" => %{"pipeline_id" => exported_callee, "pipeline_name" => "Callee"}
      }

      caller =
        pipeline_yaml(Ecto.UUID.generate(), "Caller", [
          %{
            "type" => "try",
            "steps" => [call],
            "catches" => [%{"steps" => [], "then" => "continue"}]
          }
        ])

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(caller, tenant.id, :create_only)

      [%{"steps" => [dangling]}] = read_pipeline(tenant, "Caller").implementation
      assert dangling["settings"]["pipeline_id"] == exported_callee

      callee = pipeline_yaml(exported_callee, "Callee", [])

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(callee, tenant.id, :create_only)

      landed = read_pipeline(tenant, "Callee")
      refute landed.id == exported_callee

      [%{"steps" => [remapped]}] = read_pipeline(tenant, "Caller").implementation
      assert remapped["settings"]["pipeline_id"] == landed.id
    end

    test "a call to a pipeline of the tenant is left alone", %{tenant: tenant} do
      target = pipeline_yaml(Ecto.UUID.generate(), "Target", [])
      assert {:ok, _} = Importer.apply_import(target, tenant.id, :create_only)
      target_id = read_pipeline(tenant, "Target").id

      caller =
        pipeline_yaml(Ecto.UUID.generate(), "Local Caller", [
          %{"plugin" => "call", "settings" => %{"pipeline_id" => target_id}}
        ])

      assert {:ok, _} = Importer.apply_import(caller, tenant.id, :create_only)

      other = pipeline_yaml(Ecto.UUID.generate(), "Unrelated", [])

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(other, tenant.id, :create_only)

      [step] = read_pipeline(tenant, "Local Caller").implementation
      assert step["settings"]["pipeline_id"] == target_id
    end
  end

  describe "apply_import/4 - tests, role-gated" do
    test "refuses a new test per-record when the importing actor lacks tenant_admin/developer, without crashing",
         %{tenant: tenant} do
      log_viewer = create_user()
      create_membership(log_viewer, tenant, "log_viewer")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Refused Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      assert {:ok, results} =
               Importer.apply_import(yaml, tenant.id, :create_only, actor: log_viewer)

      assert results.tests.created == 0
      assert results.tests.failed == 1

      tests = TestResource |> Ash.read!(authorize?: false, tenant: tenant.id)
      refute Enum.any?(tests, &(&1.name == "Refused Test"))
    end

    test "a developer actor can import a new test", %{tenant: tenant} do
      developer = create_user()
      create_membership(developer, tenant, "developer")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Allowed Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      assert {:ok, results} =
               Importer.apply_import(yaml, tenant.id, :create_only, actor: developer)

      assert results.tests.created == 1
      assert results.tests.failed == 0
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
    |> Ash.Changeset.for_create(
      :create,
      Alternera.PipelineFactory.with_steps(Map.merge(defaults, attrs)),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp create_pipeline_resource(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Pipeline #{System.unique_integer([:positive])}",
      host_pattern: "example.com",
      priority: 100,
      enabled: true
    }

    Pipeline
    |> Ash.Changeset.for_create(:create, PipelineFactory.to_flow(Map.merge(defaults, attrs)),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
