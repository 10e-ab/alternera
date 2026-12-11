defmodule Alternera.ExportImport.ProxyUserNameTest do
  @moduledoc """
  A Request or Async step exports its proxy user's display name
  (`proxy_user_name`) next to `proxy_user_id`, in the step's
  `configuration`. An import into another tenant acts as that tenant's
  granted user of the same name, and stores no name; a name no granted
  user has leaves the exported id. (A display name is unique in a tenant,
  so a name finds one user at most.) A document that writes a step's
  `settings`, as format version 5 did, still imports.
  """
  use Alternera.DataCase, async: true

  alias Alternera.ExportImport.{Archive, Exporter, Importer}
  alias Alternera.Pipelines.Pipeline
  alias Alternera.TestHelpers

  setup do
    %{source: TestHelpers.create_tenant(), target: TestHelpers.create_tenant()}
  end

  defp granted(tenant, name),
    do:
      TestHelpers.create_proxy_user(tenant, %{
        display_name: name,
        pipelines_may_act_as: true
      })

  defp request_step(user) do
    %{
      "id" => "item",
      "plugin" => "request",
      "settings" => %{"url" => "https://parts.example/PartCatalogSet", "proxy_user_id" => user.id}
    }
  end

  defp create_pipeline(tenant, user) do
    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Master part",
      host_pattern: "parts.callee.invalid",
      before: [],
      implementation: [request_step(user)],
      after: []
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp read_all(tenant), do: Ash.read!(Pipeline, authorize?: false, tenant: tenant.id)

  test "a Request step exports its proxy user's name in its configuration", %{source: s} do
    user = granted(s, "erp-sapi pipelines")
    exported = s |> create_pipeline(user) |> Exporter.export_pipeline()

    assert [%{"configuration" => configuration} = step] = exported["implementation"]
    refute Map.has_key?(step, "settings")
    assert configuration["proxy_user_id"] == user.id
    assert configuration["proxy_user_name"] == "erp-sapi pipelines"
  end

  test "an import into another tenant acts as its user of the same name",
       %{source: s, target: t} do
    yaml =
      s
      |> create_pipeline(granted(s, "erp-sapi pipelines"))
      |> Exporter.export_pipeline()
      |> Exporter.to_yaml()

    local = granted(t, "erp-sapi pipelines")

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)

    assert [%{implementation: [step]}] = read_all(t)

    assert step["settings"] == %{
             "url" => "https://parts.example/PartCatalogSet",
             "proxy_user_id" => local.id
           }
  end

  test "an Async step's proxy user is found by name too", %{source: s, target: t} do
    user = granted(s, "auditor")

    async = %{
      "id" => "start-audit",
      "type" => "async",
      "settings" => %{"proxy_user_id" => user.id},
      "steps" => [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}]
    }

    yaml =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: s.id,
        name: "Audited",
        host_pattern: "audited.invalid",
        before: [async],
        implementation: [%{"id" => "next", "type" => "continue"}],
        after: []
      })
      |> Ash.create!(authorize?: false, tenant: s.id)
      |> Exporter.export_pipeline()
      |> Exporter.to_yaml()

    local = granted(t, "auditor")

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [%{before: [step]}] = read_all(t)
    assert step["settings"] == %{"proxy_user_id" => local.id}
    assert [%{"id" => "ret"}] = step["steps"]
  end

  test "a pipeline imported over itself reads as unchanged, the name stored nowhere",
       %{source: s} do
    pipeline = create_pipeline(s, granted(s, "erp-sapi pipelines"))
    yaml = pipeline |> Exporter.export_pipeline() |> Exporter.to_yaml()

    for mode <- [:update_existing, :overwrite_all] do
      assert {:ok, preview} = Importer.validate(yaml, s.id, mode: mode)
      assert preview.summary.pipelines == %{create: 0, update: 0, skip: 1}
      assert preview.changes == []

      assert {:ok, %{pipelines: %{unchanged: 1, updated: 0}}} =
               Importer.apply_import(yaml, s.id, mode)
    end

    assert [%{implementation: [step]}] = read_all(s)
    refute Map.has_key?(step["settings"], "proxy_user_name")
  end

  test "a name only an ungranted user has finds no one: the exported id is kept",
       %{source: s, target: t} do
    exported = granted(s, "shared")

    yaml =
      s
      |> create_pipeline(exported)
      |> Exporter.export_pipeline()
      |> Exporter.to_yaml()

    TestHelpers.create_proxy_user(t, %{display_name: "shared"})

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, t.id, :create_only)
    assert [%{implementation: [%{"settings" => %{"proxy_user_id" => id}}]}] = read_all(t)
    assert id == exported.id
  end

  # A version 6 document with one Request step acting as `id`, named `name`.
  defp named_document(id, name) do
    Exporter.to_yaml(%{
      "format_version" => 6,
      "resource_type" => "pipeline",
      "name" => "Named",
      "host_pattern" => "named.callee.invalid",
      "before" => [],
      "implementation" => [
        %{
          "id" => "call-it",
          "plugin" => "request",
          "configuration" => %{
            "url" => "https://parts.example/",
            "proxy_user_id" => id,
            "proxy_user_name" => name
          }
        }
      ],
      "after" => [],
      "on_error" => []
    })
  end

  defp imported_user(tenant) do
    assert [%{implementation: [%{"settings" => %{"proxy_user_id" => id}}]}] = read_all(tenant)
    id
  end

  test "an id the tenant has keeps its user, though not granted, whatever its name",
       %{target: t} do
    revoked = TestHelpers.create_proxy_user(t, %{display_name: "erp (old)"})
    granted(t, "erp")

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(named_document(revoked.id, "erp"), t.id, :create_only)

    assert imported_user(t) == revoked.id
  end

  test "an id is matched trimmed, as the pipeline checks it", %{target: t} do
    revoked = TestHelpers.create_proxy_user(t, %{display_name: "erp (old)"})
    granted(t, "erp")

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(named_document(" #{revoked.id} ", "erp"), t.id, :create_only)

    assert String.trim(imported_user(t)) == revoked.id
  end

  test "a step with both settings and configuration imports its configuration, with a warning",
       %{target: t} do
    user = granted(t, "erp")

    document =
      Exporter.to_yaml(%{
        "format_version" => 6,
        "resource_type" => "pipeline",
        "name" => "Both",
        "host_pattern" => "both.callee.invalid",
        "before" => [],
        "implementation" => [
          request_step(user)
          |> Map.put("configuration", %{
            "url" => "https://new.example/",
            "proxy_user_id" => user.id
          })
        ],
        "after" => [],
        "on_error" => []
      })

    assert {:ok, %{warnings: warnings}} = Importer.validate(document, t.id)

    assert Enum.any?(
             warnings,
             &(&1 =~ ~s(step "item" has both configuration and settings))
           )

    assert {:ok, %{pipelines: %{created: 1}}} =
             Importer.apply_import(document, t.id, :create_only)

    assert [%{implementation: [%{"settings" => %{"url" => "https://new.example/"}}]}] =
             read_all(t)
  end

  test "an archive names the proxy users its pipelines act as", %{source: s} do
    user = granted(s, "erp-sapi pipelines")
    pipeline = create_pipeline(s, user)

    assert {:ok, zip} = Archive.create_archive([], [pipeline], s)
    {:ok, entries} = :zip.unzip(zip, [:memory])

    assert Enum.any?(entries, fn {name, content} ->
             to_string(name) =~ "pipelines/" and content =~ "proxy_user_name: erp-sapi pipelines"
           end)
  end

  test "a pipeline map without a tenant exports without the names" do
    exported =
      Exporter.export_pipeline(%{
        id: "p",
        name: "No tenant",
        description: nil,
        host_pattern: "*",
        priority: 100,
        enabled: true,
        conditions: [],
        before: [],
        implementation: [request_step(%{id: Ecto.UUID.generate()})],
        after: [],
        on_error: [],
        labels: %{}
      })

    assert [%{"configuration" => configuration}] = exported["implementation"]
    refute Map.has_key?(configuration, "proxy_user_name")
  end

  test "a step's settings, as version 5 wrote them, still import", %{source: s} do
    user = granted(s, "erp-sapi pipelines")

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 5,
        "resource_type" => "pipeline",
        "name" => "Version 5",
        "host_pattern" => "v5.callee.invalid",
        "before" => [],
        "implementation" => [request_step(user)],
        "after" => [],
        "on_error" => []
      })

    assert {:ok, %{pipelines: %{created: 1}}} = Importer.apply_import(yaml, s.id, :create_only)
    assert [%{implementation: [%{"settings" => %{"proxy_user_id" => id}}]}] = read_all(s)
    assert id == user.id
  end

  describe "an Anypoint MQ step, which calls as a proxy user too" do
    defp mq_step(user_id) do
      %{
        "id" => "publish-order",
        "plugin" => "anypoint_mq",
        "settings" => %{
          "operation" => "publish",
          "broker_url" => "https://mq-us-east-1.anypoint.mulesoft.com/api/v1",
          "organization_id" => "org",
          "environment_id" => "env",
          "destination" => "orders",
          "proxy_user_id" => user_id
        }
      }
    end

    defp mq_pipeline(tenant, user_id) do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders to MQ",
        host_pattern: "orders.callee.invalid",
        before: [],
        implementation: [mq_step(user_id)],
        after: []
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "is refused on save when its proxy user is not granted", %{source: s} do
      revoked = TestHelpers.create_proxy_user(s, %{display_name: "not granted"})

      assert {:error, error} = mq_pipeline(s, revoked.id)
      assert Exception.message(error) =~ "is not one of this tenant's active users"

      assert {:ok, _pipeline} = mq_pipeline(s, granted(s, "mq").id)
    end

    test "exports its user's name and imports as the target's user of that name",
         %{source: s, target: t} do
      {:ok, pipeline} = mq_pipeline(s, granted(s, "mq publisher").id)
      exported = Exporter.export_pipeline(pipeline)

      assert [%{"configuration" => %{"proxy_user_name" => "mq publisher"}}] =
               exported["implementation"]

      local = granted(t, "mq publisher")

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(Exporter.to_yaml(exported), t.id, :create_only)

      assert [%{implementation: [%{"settings" => settings}]}] = read_all(t)
      assert settings["proxy_user_id"] == local.id
      refute Map.has_key?(settings, "proxy_user_name")
    end
  end

  describe "an Amazon SQS step, which calls as a proxy user and names a secret" do
    defp sqs_step(user_id, more) do
      %{
        "id" => "send-order",
        "plugin" => "sqs",
        "settings" =>
          Map.merge(
            %{
              "operation" => "send",
              "queue_url" => "https://sqs.eu-north-1.amazonaws.com/123456789012/orders",
              "access_key_id" => "AKIDEXAMPLE",
              "secret_access_key" => "{{secret.SQS_SECRET}}",
              "proxy_user_id" => user_id
            },
            more
          )
      }
    end

    defp sqs_pipeline(tenant, user_id, more \\ %{}) do
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Orders to SQS",
        host_pattern: "orders.sqs.invalid",
        before: [],
        implementation: [sqs_step(user_id, more)],
        after: []
      })
      |> Ash.create(authorize?: false, tenant: tenant.id)
    end

    test "is refused on save when its proxy user is not granted, or a plain field holds a secret",
         %{source: s} do
      Alternera.TenantVarFixtures.create_variable(s.id, "SQS_SECRET", "k", secret: true)
      revoked = TestHelpers.create_proxy_user(s, %{display_name: "not granted"})

      assert {:error, error} = sqs_pipeline(s, revoked.id)
      assert Exception.message(error) =~ "is not one of this tenant's active users"

      # The access key id is plain; only the secret access key takes a secret.
      user = granted(s, "sqs")

      assert {:error, error} =
               sqs_pipeline(s, user.id, %{"access_key_id" => "{{secret.SQS_SECRET}}"})

      assert Exception.message(error) =~ "SQS_SECRET"

      assert {:ok, _pipeline} = sqs_pipeline(s, user.id)
    end

    test "exports its user's name and imports as the target's user of that name",
         %{source: s, target: t} do
      Alternera.TenantVarFixtures.create_variable(s.id, "SQS_SECRET", "k", secret: true)
      Alternera.TenantVarFixtures.create_variable(t.id, "SQS_SECRET", "k", secret: true)
      {:ok, pipeline} = sqs_pipeline(s, granted(s, "sqs sender").id)
      exported = Exporter.export_pipeline(pipeline)

      assert [
               %{
                 "configuration" => %{
                   "proxy_user_name" => "sqs sender",
                   "secret_access_key" => "{{secret.SQS_SECRET}}"
                 }
               }
             ] = exported["implementation"]

      local = granted(t, "sqs sender")

      assert {:ok, %{pipelines: %{created: 1}}} =
               Importer.apply_import(Exporter.to_yaml(exported), t.id, :create_only)

      assert [%{implementation: [%{"settings" => settings}]}] = read_all(t)
      assert settings["proxy_user_id"] == local.id
      refute Map.has_key?(settings, "proxy_user_name")
    end
  end
end
