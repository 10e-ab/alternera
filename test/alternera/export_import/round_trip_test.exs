defmodule Alternera.ExportImport.RoundTripTest do
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.{Archive, Exporter, Importer}
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.Test, as: TestResource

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
          response_script: "return res.body",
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
      assert imported.response_script == "return res.body"
      assert imported.response_headers == %{"x-custom" => "value"}
      assert imported.priority == 50
      assert imported.conditions == %{"method" => "POST"}
    end
  end

  describe "a test's host_pattern" do
    test "survives export → import, and its absence reads as any host", %{
      source: source,
      target: target,
      user: user
    } do
      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Hosted",
          host_pattern: "*.example.com",
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        })

      exported = Exporter.export_test(original)
      assert exported["host_pattern"] == "*.example.com"

      assert {:ok, %{tests: %{created: 1}}} =
               Importer.apply_import(Exporter.to_yaml(exported), target.id, :create_only)

      older = exported |> Map.delete("host_pattern") |> Map.put("name", "Older export")

      assert {:ok, %{tests: %{created: 1}}} =
               Importer.apply_import(Exporter.to_yaml(older), target.id, :create_only)

      tests = TestResource |> Ash.read!(authorize?: false, tenant: target.id)
      assert Enum.find(tests, &(&1.name == "Hosted")).host_pattern == "*.example.com"
      assert Enum.find(tests, &(&1.name == "Older export")).host_pattern == nil
    end

    test "a changed host_pattern shows in the preview", %{source: source, user: user} do
      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Moved",
          host_pattern: "api.example.com",
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        })

      yaml =
        original
        |> Exporter.export_test()
        |> Map.put("host_pattern", "web.example.com")
        |> Exporter.to_yaml()

      assert {:ok, preview} = Importer.validate(yaml, source.id, mode: :update_existing)
      assert [%{diff: diff}] = preview.changes
      assert %{from: "api.example.com", to: "web.example.com"} = diff["host_pattern"]
    end
  end

  describe "single-file body round-trip" do
    test "a binary body survives a single-file export → import", %{
      source: source,
      target: target,
      user: user
    } do
      binary_body = :binary.copy(<<0, 255, 42, 159>>, 100)
      refute String.valid?(binary_body)

      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Single Binary",
          request_binary_body: <<7, 0, 250>>,
          response_binary_body: binary_body,
          response_content_type: "application/octet-stream"
        })

      yaml = original |> Exporter.export_test() |> Exporter.to_yaml()

      # Re-import onto the source: the decoded body diffs clean
      assert {:ok, preview} = Importer.validate(yaml, source.id)
      assert preview.valid
      assert preview.summary.tests.skip == 1

      assert {:ok, %{tests: %{created: 1}}} = Importer.apply_import(yaml, target.id, :create_only)

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Single Binary"))

      assert imported.response_binary_body == binary_body
      assert imported.response_storage_type == :inline_binary
      assert imported.request_binary_body == <<7, 0, 250>>
      assert imported.request_storage_type == :inline_binary
    end

    test "a large text body survives a single-file export → import", %{
      source: source,
      target: target,
      user: user
    } do
      large_body = String.duplicate("payload-", 10_000)

      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Single Large",
          response_text_body: large_body
        })

      yaml = original |> Exporter.export_test() |> Exporter.to_yaml()

      assert {:ok, %{tests: %{created: 1}}} = Importer.apply_import(yaml, target.id, :create_only)

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Single Large"))

      assert Exporter.effective_response_body(imported) == large_body
    end

    test "a body the file cannot deliver is a preview error, not a silent drop", %{
      source: source
    } do
      # An old single-file export carrying a sidecar reference it has no sidecar for
      referenced =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Orphan Ref",
          "type" => "mock",
          "response" => %{"status_code" => 200, "body" => %{"body_ref" => "sha256:abc"}}
        })

      assert {:ok, preview} = Importer.validate(referenced, source.id)
      refute preview.valid
      assert [error] = preview.errors
      assert error =~ "Orphan Ref"
      assert error =~ "response body"

      corrupt =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Corrupt Base64",
          "type" => "mock",
          "response" => %{
            "status_code" => 200,
            "body" => "not base64!!",
            "body_encoding" => "base64"
          }
        })

      assert {:ok, preview} = Importer.validate(corrupt, source.id)
      refute preview.valid
      assert [error] = preview.errors
      assert error =~ "Corrupt Base64"
    end
  end

  describe "test configuration and probe round-trip" do
    test "export → import carries the matching and diff configuration", %{
      source: source,
      target: target,
      user: user
    } do
      similarity = %{"threshold" => 0.8, "weights" => %{"body" => 2}}
      url_pattern = %{"ignore_query_params" => ["ts"], "wildcards" => ["/users/*"]}
      ignored = %{"paths" => ["$.timestamp"], "headers" => ["date"]}

      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Configured Mock",
          similarity_config: similarity,
          url_pattern_config: url_pattern,
          ignored_diff_patterns: ignored
        })

      yaml = original |> Exporter.export_test() |> Exporter.to_yaml()

      # Re-import onto the source is a no-op: the preview must see no drift
      assert {:ok, preview} = Importer.validate(yaml, source.id)
      assert preview.summary.tests.skip == 1

      assert {:ok, %{tests: %{created: 1}}} = Importer.apply_import(yaml, target.id, :create_only)

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Configured Mock"))

      assert imported.similarity_config == similarity
      assert imported.url_pattern_config == url_pattern
      assert imported.ignored_diff_patterns == ignored
    end

    test "export → import brings a probe back runnable", %{
      source: source,
      target: target,
      user: user
    } do
      set_feature_flag(:probes_enabled, true)

      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Health Probe",
          type: :probe,
          target_url: "https://api.example.com/health",
          target_method: "HEAD",
          timeout_ms: 5_000,
          cron_schedule: "*/5 * * * *",
          schedule_enabled: true,
          use_host_auth: false,
          assertions: %{"status_code" => 204}
        })

      yaml = original |> Exporter.export_test() |> Exporter.to_yaml()

      assert {:ok, preview} = Importer.validate(yaml, source.id)
      assert preview.summary.tests.skip == 1

      assert {:ok, %{tests: %{created: 1, failed: 0}}} =
               Importer.apply_import(yaml, target.id, :create_only)

      imported =
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Health Probe"))

      assert imported.type == :probe
      assert imported.target_url == "https://api.example.com/health"
      assert imported.target_method == "HEAD"
      assert imported.timeout_ms == 5_000
      assert imported.cron_schedule == "*/5 * * * *"
      assert imported.schedule_enabled == true
      assert imported.use_host_auth == false
      assert imported.assertions == %{"status_code" => 204}
    end

    test "a probe's environment travels by its name; one the target lacks is left unset", %{
      source: source,
      target: target,
      user: user
    } do
      set_feature_flag(:probes_enabled, true)

      environment = fn tenant ->
        Alternera.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{tenant_id: tenant.id, name: "Staging"})
        |> Ash.create!(authorize?: false, tenant: tenant.id)
      end

      staging = environment.(source)

      {:ok, original} =
        create_test_resource(source, user, %{
          name: "Staging Probe",
          type: :probe,
          target_url: "https://api.example.com/health",
          environment_id: staging.id
        })

      exported = Exporter.export_test(original)
      assert exported["probe"]["environment"] == "Staging"
      yaml = Exporter.to_yaml(exported)

      probe = fn ->
        TestResource
        |> Ash.read!(authorize?: false, tenant: target.id)
        |> Enum.find(&(&1.name == "Staging Probe"))
      end

      # The target has no environment of that name: said first, left unset.
      assert {:ok, preview} = Importer.validate(yaml, target.id)
      assert [warning] = Enum.filter(preview.warnings, &(&1 =~ "environment"))
      assert warning =~ "Staging Probe"
      assert warning =~ "Staging"

      assert {:ok, %{tests: %{created: 1, failed: 0}}} =
               Importer.apply_import(yaml, target.id, :create_only)

      assert is_nil(probe.().environment_id)

      # With one, an update names the target's own.
      here = environment.(target)
      assert {:ok, preview} = Importer.validate(yaml, target.id, mode: :update_existing)
      refute Enum.any?(preview.warnings, &(&1 =~ "environment"))
      assert preview.summary.tests.update == 1

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(yaml, target.id, :update_existing)

      assert probe.().environment_id == here.id

      assert {:ok, preview} = Importer.validate(yaml, target.id, mode: :update_existing)
      assert preview.summary.tests.update == 0
    end

    test "a probe target change shows in the preview and lands on merge", %{
      source: source,
      user: user
    } do
      set_feature_flag(:probes_enabled, true)

      {:ok, probe} =
        create_test_resource(source, user, %{
          name: "Moving Probe",
          type: :probe,
          target_url: "https://old.example.com/ping"
        })

      exported = Exporter.export_test(probe)
      moved = put_in(exported, ["probe", "target_url"], "https://new.example.com/ping")
      yaml = Exporter.to_yaml(moved)

      assert {:ok, preview} = Importer.validate(yaml, source.id, mode: :update_existing)

      assert [%{diff: %{"target_url" => %{to: "https://new.example.com/ping"}}}] =
               preview.changes

      assert {:ok, %{tests: %{updated: 1}}} =
               Importer.apply_import(yaml, source.id, :update_existing)

      assert Ash.get!(TestResource, probe.id, authorize?: false, tenant: source.id).target_url ==
               "https://new.example.com/ping"
    end
  end

  describe "probes feature off" do
    test "an imported probe is skipped, warned about in the preview, and not created", %{
      source: source,
      target: target,
      user: user
    } do
      set_feature_flag(:probes_enabled, true)

      {:ok, probe} =
        create_test_resource(source, user, %{
          name: "Flagged Probe",
          type: :probe,
          target_url: "https://api.example.com/health"
        })

      yaml = probe |> Exporter.export_test() |> Exporter.to_yaml()

      set_feature_flag(:probes_enabled, false)

      assert {:ok, preview} = Importer.validate(yaml, target.id)
      assert preview.summary.tests.skip == 1
      assert preview.summary.tests.create == 0
      assert Enum.any?(preview.warnings, &(&1 =~ "probes are not enabled"))

      for mode <- [:create_only, :update_existing, :overwrite_all] do
        assert {:ok, %{tests: %{created: 0, skipped: 1, failed: 0}}} =
                 Importer.apply_import(yaml, target.id, mode)
      end

      assert [] = Ash.read!(TestResource, authorize?: false, tenant: target.id)
    end
  end

  describe "single pipeline round-trip" do
    test "export → import preserves pipeline fields", %{
      source: source,
      target: target,
      user: user
    } do
      conditions = [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]

      {:ok, original} =
        create_pipeline_resource(
          source,
          user,
          Alternera.PipelineFactory.with_steps(%{
            name: "RT Pipeline",
            host_pattern: "api.example.com",
            priority: 25,
            conditions: conditions,
            request_transformations: [
              %{"type" => "headers", "add" => %{"X-Via" => "proxy"}}
            ],
            labels: %{"env" => "staging", "team" => "edge"}
          })
        )

      # Export
      yaml = original |> Exporter.export_pipeline() |> Exporter.to_yaml()

      # Import
      assert {:ok, results} = Importer.apply_import(yaml, target.id, :create_only)
      assert results.pipelines.created == 1

      # Verify
      pipelines = Pipeline |> Ash.read!(authorize?: false, tenant: target.id)
      imported = Enum.find(pipelines, &(&1.name == "RT Pipeline"))

      assert imported != nil
      assert imported.host_pattern == "api.example.com"
      assert imported.priority == 25
      assert imported.conditions == conditions
      assert imported.before == original.before
      assert imported.implementation == original.implementation
      assert imported.after == original.after
      assert imported.on_error == original.on_error
      assert imported.deadline_ms == original.deadline_ms
      assert [%{"plugin" => "rewrite"}] = Flow.split(imported).request
      assert imported.labels == %{"env" => "staging", "team" => "edge"}
    end
  end

  describe "bulk archive round-trip" do
    test "export all → import to empty tenant", %{source: source, target: target, user: user} do
      {:ok, test1} = create_test_resource(source, user, %{name: "Bulk Test 1", status_code: 200})
      {:ok, test2} = create_test_resource(source, user, %{name: "Bulk Test 2", status_code: 404})
      {:ok, pipeline1} = create_pipeline_resource(source, user, %{name: "Bulk Pipeline 1"})

      # Export as ZIP
      {:ok, zip} = Archive.create_archive([test1, test2], [pipeline1], source)

      # Import
      assert {:ok, results} = Importer.apply_import(zip, target.id, :create_only)
      assert results.tests.created == 2
      assert results.pipelines.created == 1

      # Verify tests
      tests = TestResource |> Ash.read!(authorize?: false, tenant: target.id)
      assert length(tests) == 2
      assert Enum.any?(tests, &(&1.name == "Bulk Test 1"))
      assert Enum.any?(tests, &(&1.name == "Bulk Test 2"))

      # Verify pipelines
      pipelines = Pipeline |> Ash.read!(authorize?: false, tenant: target.id)
      assert length(pipelines) == 1
      assert hd(pipelines).name == "Bulk Pipeline 1"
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

      assert {:ok, preview} = Importer.validate(zip, source.id, mode: :update_existing)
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

      # Body files must live in the tenant's part of the storage root —
      # anything else is rejected at write time.
      path =
        Path.join([
          Alternera.BodyStorage.storage_root(),
          source.id,
          "rt_body_#{System.unique_integer([:positive])}.txt"
        ])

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
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
