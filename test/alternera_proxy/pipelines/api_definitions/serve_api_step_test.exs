defmodule AlterneraProxy.Pipelines.ApiDefinitions.ServeApiStepTest do
  @moduledoc """
  A Serve API definition step as the proxy serves it
  (`ApiDefinitions.StepSettings`, `api_definition: :document`): the save
  check of the name, the whole document read when the pipeline is
  prepared, its registry schemas under components and its base path as
  servers, a preview answering with it, and Drift leaving the pipeline
  that serves it out of the ones the definition does not describe.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Plugins.ServeApi
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"
  @order %{"type" => "object", "required" => ["sku"]}

  @paths %{
    "/orders" => %{
      "post" => %{
        "requestBody" => %{
          "content" => %{"application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}}
        },
        "responses" => %{"201" => %{"description" => "created"}}
      }
    }
  }

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    {:ok, _schema} =
      Schema.create(%{tenant_id: tenant.id, name: "shop/Order", body: @order},
        actor: user,
        tenant: tenant.id
      )

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => @paths
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, tenant: tenant, user: user, definition: definition}
  end

  defp step(settings), do: %{"id" => "serve", "plugin" => "serve_api", "settings" => settings}

  defp create_pipeline(ctx, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "OpenAPI document",
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "equals", "value" => "/v1/openapi.json"}
        ],
        before: [step(settings)],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create(tenant: ctx.tenant.id)
  end

  test "a save refuses a name no definition has", ctx do
    assert {:ok, _pipeline} = create_pipeline(ctx, %{"api_definition" => "Shop"})

    assert {:error, error} = create_pipeline(ctx, %{"api_definition" => "Nope"})
    assert Exception.message(error) =~ "api_definition: there is no API definition named Nope"
  end

  test "the settings hold the whole document, its registry schemas under components", ctx do
    lookup = SchemaRegistry.lookup(ctx.tenant.id, :newest)

    assert {:ok, %{"api_definition" => read}} =
             StepSettings.resolve_settings(
               ServeApi,
               %{"api_definition" => "Shop"},
               %{tenant_id: ctx.tenant.id, schemas: :newest},
               lookup
             )

    assert read["name"] == "Shop"
    assert read["revision"] == ctx.definition.revision
    document = read["document"]
    assert document["servers"] == [%{"url" => "/v1"}]
    assert document["components"]["schemas"]["Order"] == @order

    assert get_in(document, [
             "paths",
             "/orders",
             "post",
             "requestBody",
             "content",
             "application/json",
             "schema"
           ]) == %{"$ref" => "#/components/schemas/Order"}

    # YAML is written by the step, and only for format yaml.
    refute Map.has_key?(read, "yaml")
  end

  test "a version range serves the release it picks", ctx do
    {:ok, _release} = Versions.release(ctx.tenant.id, ctx.definition.id, "1.0.0")

    assert {:ok, %{"api_definition" => read}} =
             StepSettings.resolve_settings(
               ServeApi,
               %{"api_definition" => "Shop", "api_definition_version" => "^1.0"},
               %{tenant_id: ctx.tenant.id, schemas: :newest},
               SchemaRegistry.lookup(ctx.tenant.id, :newest)
             )

    assert read["version"] == "1.0.0"
    assert read["document"]["components"]["schemas"]["Order"] == @order

    assert {:ok, %{definition: %{version: "1.0.0"}}} =
             ServeApi.init(%{"api_definition" => read, "api_definition_version" => "^1.0"})

    assert ServeApi.describe(%{"api_definition" => "Shop", "api_definition_version" => "^1.0"}) ==
             "Answers with API definition Shop ^1.0 as JSON"

    assert ServeApi.describe(%{"api_definition" => "Shop"}) ==
             "Answers with API definition Shop (Active version) as JSON"
  end

  test "a yaml step answers with the proxy's YAML", ctx do
    {:ok, %{"api_definition" => read}} =
      StepSettings.resolve_settings(
        ServeApi,
        %{"api_definition" => "Shop"},
        %{tenant_id: ctx.tenant.id, schemas: :newest},
        SchemaRegistry.lookup(ctx.tenant.id, :newest)
      )

    assert {:ok, %{definition: %{body: body}}} =
             ServeApi.init(%{"api_definition" => read, "format" => "yaml"})

    assert body =~ ~r/\Aopenapi: 3\.1\.0\n/
    assert body =~ "#/components/schemas/Order"
  end

  test "a preview answers with the document", ctx do
    pipeline = %{
      id: "preview",
      name: "preview",
      tenant_id: ctx.tenant.id,
      host_pattern: @host,
      conditions: [],
      parameters: [],
      before: [step(%{"api_definition" => "Shop"})],
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      after: [],
      on_error: []
    }

    exchange = %{
      id: "019a0000-0000-7000-8000-000000000003",
      tenant_id: ctx.tenant.id,
      method: "GET",
      url: "https://#{@host}/v1/openapi.json",
      request_headers: %{},
      request_text_body: "",
      status_code: 200,
      response_headers: %{},
      response_text_body: ""
    }

    result =
      pipeline
      |> Preview.run(exchange, body_transformations_enabled: true, body_cap: 100_000)
      |> inspect(limit: :infinity, printable_limit: :infinity)

    assert result =~ ~s(served: "Shop")
    assert result =~ "application/json"
    assert result =~ ~s(\\"openapi\\": \\"3.1.0\\")
  end

  test "a definition that is gone fails the preparation", ctx do
    prepared =
      %{
        id: "p",
        name: "p",
        on_receive: [step(%{"api_definition" => "Gone"})],
        on_send: [],
        on_error: []
      }
      |> Runner.prepare_pipeline(%{
        pipeline_id: "p",
        pipeline_name: "p",
        tenant_id: ctx.tenant.id,
        schemas: :newest
      })
      |> inspect(limit: :infinity, printable_limit: :infinity)

    assert prepared =~ "api_definition: there is no API definition named Gone"
  end

  test "Drift does not list the pipeline that serves the definition", ctx do
    {:ok, _pipeline} = create_pipeline(ctx, %{"api_definition" => "Shop"})

    {:ok, report} = Drift.report(ctx.definition)
    assert report.undocumented == []
  end
end
