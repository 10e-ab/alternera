defmodule AlterneraProxy.ExportImport.ExporterTest do
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
  end

  describe "export_test/1" do
    test "exports a mock test with correct structure", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      result = Exporter.export_test(test)

      assert result["format_version"] == Format.current_version()
      assert result["resource_type"] == "test"
      assert result["id"] == test.id
      assert result["name"] == test.name
      assert result["type"] == "mock"
      assert result["priority"] == 100
      assert result["enabled"] == true
    end

    test "exports response fields", %{tenant: tenant, user: user} do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          status_code: 200,
          response_text_body: ~s({"ok": true}),
          response_content_type: "application/json",
          response_headers: %{"x-custom" => "value"}
        })

      result = Exporter.export_test(test)
      response = result["response"]

      assert response["status_code"] == 200
      assert response["body"] == ~s({"ok": true})
      assert response["content_type"] == "application/json"
      assert response["headers"] == %{"x-custom" => "value"}
    end

    test "exports conditions and assertions", %{tenant: tenant, user: user} do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          conditions: %{"method" => "POST", "url_pattern" => "/api/login"},
          assertions: %{"status_code" => 200}
        })

      result = Exporter.export_test(test)
      assert result["conditions"] == %{"method" => "POST", "url_pattern" => "/api/login"}
      assert result["assertions"] == %{"status_code" => 200}
    end

    test "exports labels", %{tenant: tenant, user: user} do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          labels: %{"area" => "auth", "team" => "backend"}
        })

      result = Exporter.export_test(test)
      assert result["labels"] == %{"area" => "auth", "team" => "backend"}
    end

    test "single-file export inlines a binary body as base64", %{tenant: tenant, user: user} do
      binary_body = :binary.copy(<<0, 255, 42, 159>>, 100)

      {:ok, test} =
        create_test_resource(tenant, user, %{
          response_binary_body: binary_body,
          response_content_type: "application/octet-stream"
        })

      result = Exporter.export_test(test)
      assert result["response"]["body_encoding"] == "base64"
      assert result["response"]["body"] == Base.encode64(binary_body)

      # and the file is still plain, parseable YAML carrying it
      assert {:ok, parsed} = result |> Exporter.to_yaml() |> YamlElixir.read_from_string()
      assert Base.decode64!(parsed["response"]["body"]) == binary_body
    end

    test "single-file export keeps a large text body inline", %{tenant: tenant, user: user} do
      large_body = String.duplicate("payload-", 10_000)

      {:ok, test} =
        create_test_resource(tenant, user, %{
          response_text_body: large_body,
          response_content_type: "text/plain"
        })

      result = Exporter.export_test(test)
      assert result["response"]["body"] == large_body
      refute Map.has_key?(result["response"], "body_encoding")
    end

    test "the archive form references large and binary bodies instead", %{
      tenant: tenant,
      user: user
    } do
      {:ok, test} =
        create_test_resource(tenant, user, %{
          request_binary_body: <<0, 1, 2>>,
          response_text_body: String.duplicate("payload-", 10_000)
        })

      result = Exporter.export_test(test, bodies: :ref)
      assert %{"body_ref" => "sha256:" <> _} = result["response"]["body"]
      assert %{"body_ref" => "sha256:" <> _} = result["request"]["body"]
      assert result["request"]["body_encoding"] == "binary"
    end

    test "exported YAML is parseable", %{tenant: tenant, user: user} do
      {:ok, test} = create_test_resource(tenant, user)
      yaml = test |> Exporter.export_test() |> Exporter.to_yaml()

      assert {:ok, parsed} = YamlElixir.read_from_string(yaml)
      assert parsed["format_version"] == Format.current_version()
      assert parsed["resource_type"] == "test"
    end
  end

  describe "export_pipeline/1" do
    test "exports a pipeline with correct structure", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline_resource(tenant, user)
      result = Exporter.export_pipeline(pipeline)

      assert result["format_version"] == Format.current_version()
      assert result["resource_type"] == "pipeline"
      assert result["name"] == pipeline.name
      assert result["host_pattern"] == "example.com"
      assert result["priority"] == 100
      assert result["enabled"] == true
    end

    test "exports conditions and steps", %{tenant: tenant, user: user} do
      conditions = [%{"type" => "path", "operator" => "starts_with", "value" => "/api"}]
      transforms = [%{"type" => "headers", "add" => %{"X-Proxied" => "true"}}]

      {:ok, pipeline} =
        create_pipeline_resource(tenant, user, %{
          conditions: conditions,
          request_transformations: transforms
        })

      result = Exporter.export_pipeline(pipeline)
      assert result["conditions"] == conditions

      refute Map.has_key?(result, "steps")

      # Format version 5 writes the sections (spec 056): the request steps in
      # Before, the pivot the old shape converts to, and an empty After.
      for key <- ["on_receive", "on_send", "continue"], do: refute(Map.has_key?(result, key))

      refute Map.has_key?(result, "flow")

      assert %{request: request, pivot: %{kind: :upstream}, response: []} =
               Flow.split(result)

      assert request == [
               %{
                 "id" => "rewrite-1",
                 "plugin" => "rewrite",
                 "configuration" => %{"rewrites" => transforms}
               }
             ]

      assert result["on_error"] == []
      assert result["deadline_ms"] == 10_000
      assert result["body_max_bytes"] == nil
      assert result["over_limit"] == "refuse"
    end

    test "exports pipeline labels", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline_resource(tenant, user, %{labels: %{"env" => "staging"}})
      assert Exporter.export_pipeline(pipeline)["labels"] == %{"env" => "staging"}
    end

    test "exported pipeline YAML is parseable", %{tenant: tenant, user: user} do
      {:ok, pipeline} = create_pipeline_resource(tenant, user)
      yaml = pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()

      assert {:ok, parsed} = YamlElixir.read_from_string(yaml)
      assert parsed["format_version"] == Format.current_version()
      assert parsed["resource_type"] == "pipeline"
    end

    # A step's configuration is data: its keys stay alphabetical, at any
    # depth, though `type` and `name` rank first in a node.
    test "pipeline YAML reads in the editor's order and parses back unchanged" do
      branch_step = %{
        "id" => "numeric",
        "plugin" => "request",
        "timeout_ms" => 30_000,
        "configuration" => %{
          "url" => "https://example.com/",
          "method" => "GET",
          "target" => %{"type" => "vars", "name" => "part", "in" => "body"}
        },
        "description" => "Get numeric attributes"
      }

      choice = %{
        "type" => "choice",
        "id" => "has-class",
        "description" => "Has a class?",
        "otherwise" => [%{"id" => "none", "plugin" => "fail", "configuration" => %{}}],
        "branches" => [
          %{
            "steps" => [branch_step],
            "when" => [
              %{
                "type" => "step",
                "id" => "class",
                "output" => "body",
                "path" => "value.0",
                "operator" => "exists"
              }
            ]
          }
        ]
      }

      pipeline = %{
        "format_version" => Format.current_version(),
        "resource_type" => "pipeline",
        "id" => "p1",
        "name" => "Master part",
        "description" => "Called only",
        "enabled" => true,
        "host_pattern" => "example.com",
        "conditions" => [],
        "priority" => 100,
        "deadline_ms" => 30_000,
        "labels" => %{"b" => "2", "a" => "1"},
        "before" => [],
        "implementation" => [choice],
        "after" => [],
        "on_error" => []
      }

      yaml = Exporter.to_yaml(pipeline)

      assert top_level_keys(yaml) ==
               ~w(format_version resource_type id name description enabled host_pattern
                  conditions priority deadline_ms labels before implementation after on_error)

      assert yaml =~
               ~r/- id: has-class\n\s+description: Has a class\?\n\s+type: choice\n\s+branches:\n\s+- when:\n\s+- id: class\n\s+type: step\n\s+output: body\n\s+path: value.0\n\s+operator: exists\n\s+steps:\n\s+- id: numeric\n\s+description: Get numeric attributes\n\s+plugin: request\n\s+configuration:\n\s+method: GET\n\s+target:\n\s+in: body\n\s+name: part\n\s+type: vars\n\s+url: https:\/\/example.com\/\n\s+timeout_ms: 30000\n\s+otherwise:/

      assert {:ok, ^pipeline} = YamlElixir.read_from_string(yaml)
    end
  end

  defp top_level_keys(yaml) do
    ~r/^([a-z_]+):/m |> Regex.scan(yaml, capture: :all_but_first) |> List.flatten()
  end

  describe "export_settings/1" do
    test "exports tenant settings grouped by category", %{tenant: tenant} do
      result = Exporter.export_settings(tenant)

      assert result["format_version"] == Format.current_version()
      assert result["resource_type"] == "tenant_settings"
      assert is_map(result["recording"])
      assert is_map(result["protocol"])
      assert is_map(result["ssl"])
      assert is_map(result["rate_limits"])
      assert is_map(result["pool"])
      assert is_map(result["masking"])
      assert is_map(result["retention"])
      assert is_map(result["storage"])
      assert is_map(result["connection_quota"])
      assert is_map(result["redaction"])
      assert is_map(result["monitor"])
      assert is_map(result["testing"])
      assert is_map(result["reverse_proxy"])
    end

    test "carries the spool threshold in the protocol section", %{tenant: tenant} do
      result = Exporter.export_settings(tenant)
      assert result["protocol"]["spool_threshold_bytes"] == 1_048_576
    end

    test "carries the script cache size in the protocol section", %{tenant: tenant} do
      result = Exporter.export_settings(tenant)
      assert result["protocol"]["script_cache_max_entries"] == 256
    end

    test "redaction pipelines travel in their own section, apart from the masking lists", %{
      tenant: tenant
    } do
      {:ok, tenant} =
        Ash.update(
          tenant,
          %{redaction_enabled: true, redact_headers: ["authorization"], mask_headers: ["cookie"]},
          action: :update_masking,
          authorize?: false
        )

      result = Exporter.export_settings(tenant)

      assert result["redaction"]["redaction_enabled"] == true
      assert result["redaction"]["redact_headers"] == ["authorization"]
      assert result["masking"]["mask_headers"] == ["cookie"]
      refute Map.has_key?(result["masking"], "redaction_enabled")
    end

    test "recording section has correct fields", %{tenant: tenant} do
      result = Exporter.export_settings(tenant)
      recording = result["recording"]

      assert Map.has_key?(recording, "recording_mode")
      assert recording["database_outage_policy"] == "hold"
      assert Map.has_key?(recording, "recorded_hosts")
      assert Map.has_key?(recording, "ignored_hosts")
    end

    test "exported settings YAML is parseable", %{tenant: tenant} do
      yaml = tenant |> Exporter.export_settings() |> Exporter.to_yaml()

      assert {:ok, parsed} = YamlElixir.read_from_string(yaml)
      assert parsed["format_version"] == Format.current_version()
      assert parsed["resource_type"] == "tenant_settings"
    end
  end

  describe "extract_body/2" do
    test "returns nil for nil body" do
      assert {nil, %{}} = Exporter.extract_body(nil, :text)
    end

    test "returns nil for empty body" do
      assert {nil, %{}} = Exporter.extract_body("", :text)
    end

    test "inlines small text bodies" do
      body = "small body"
      assert {^body, %{}} = Exporter.extract_body(body, :text)
    end

    test "returns body_ref for large text bodies" do
      body = String.duplicate("x", 65 * 1024)
      {result, bodies} = Exporter.extract_body(body, :text)

      assert %{"body_ref" => "sha256:" <> hash} = result
      assert Map.has_key?(bodies, hash)
      assert bodies[hash] == body
    end

    test "always returns body_ref for binary bodies" do
      body = <<0, 1, 2, 3, 4, 5>>
      {result, bodies} = Exporter.extract_body(body, :binary)

      assert %{"body_ref" => "sha256:" <> hash} = result
      assert bodies[hash] == body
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
    |> Ash.Changeset.for_create(
      :create,
      AlterneraProxy.PipelineFactory.with_steps(Map.merge(defaults, attrs)),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end

  defp create_pipeline_resource(tenant, user, attrs \\ %{}) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Pipeline #{System.unique_integer([:positive])}",
      host_pattern: "example.com",
      priority: 100,
      enabled: true
    }

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      AlterneraProxy.PipelineFactory.with_steps(Map.merge(defaults, attrs)),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create(tenant: tenant.id)
  end
end
