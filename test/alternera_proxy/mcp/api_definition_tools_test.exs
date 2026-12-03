defmodule AlterneraProxy.Mcp.ApiDefinitionToolsTest do
  @moduledoc "The MCP tools of API definitions (`Mcp.ApiDefinitionTools`)."

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.ApiDefinitionTools
  alias AlterneraProxy.Mcp.VersionTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  @openapi_30 """
  openapi: 3.0.3
  info: {title: Shop, version: "1"}
  paths:
    /orders/{id}:
      get:
        operationId: Get order
        parameters:
          - {name: id, in: path, required: true, schema: {type: string}}
        responses:
          "200":
            description: ok
            content:
              application/json:
                schema: {$ref: "#/components/schemas/Order"}
  components:
    schemas:
      Order:
        type: object
        properties:
          note: {type: string, nullable: true}
  """

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(module \\ ApiDefinitionTools, action, args, ctx) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  test "an OpenAPI 3.0 file is imported, listed, read whole, re-imported and deleted", ctx do
    assert {:ok, imported} =
             run(
               :import_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], text: @openapi_30},
               ctx
             )

    assert imported.openapi_version == "3.0"
    assert imported.schemas_created == ["shop/Order"]
    assert imported.api_definition.operations == 1

    assert {:ok, %{count: 1, api_definitions: [%{name: "Shop", hosts: [@host]} = listed]}} =
             run(:list_api_definitions, %{}, ctx)

    # The list reads no document: get_api_definition gives its title and count.
    refute Map.has_key?(listed, :operations)
    refute Map.has_key?(listed, :title)

    assert {:ok, %{source: stored}} = run(:get_api_definition, %{name: "Shop"}, ctx)
    refute stored =~ "components:"

    assert {:ok, %{source: whole, missing_schemas: []}} =
             run(:get_api_definition, %{name: "Shop", whole: true}, ctx)

    whole = YamlElixir.read_from_string!(whole)

    assert whole["components"]["schemas"]["Order"]["properties"]["note"]["type"] ==
             ["string", "null"]

    # The re-import no longer has Order: it is kept and named.
    without = String.replace(@openapi_30, ~r/components:.*\z/s, "")
    without = String.replace(without, ~s({$ref: "#/components/schemas/Order"}), "{type: object}")

    assert {:ok, %{schemas_no_longer_in_file: ["shop/Order"]}} =
             run(:import_api_definition, %{name: "Shop", text: without}, ctx)

    assert {:ok, %{deleted: true}} = run(:delete_api_definition, %{name: "Shop"}, ctx)
    assert {:error, error} = run(:get_api_definition, %{name: "Shop"}, ctx)
    assert Exception.message(error) =~ "No API definition named"
  end

  test "a new definition without a namespace is refused as missing one, not as misnamed", ctx do
    assert {:error, error} =
             run(:import_api_definition, %{name: "Shop", hosts: [@host], text: @openapi_30}, ctx)

    assert Exception.message(error) =~ "a new definition needs one"
    refute Exception.message(error) =~ "use letters"

    assert {:error, error} =
             run(
               :import_api_definition,
               %{name: "Shop", namespace: "bad space", hosts: [@host], text: @openapi_30},
               ctx
             )

    assert Exception.message(error) =~ "use letters"
  end

  test "the releases say whether a release now would differ, a re-imported schema included",
       ctx do
    assert {:ok, _imported} =
             run(
               :import_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], text: @openapi_30},
               ctx
             )

    assert {:ok, %{changed_since_newest: nil, changes: [], releases: []}} =
             run(:list_api_definition_releases, %{name: "Shop"}, ctx)

    assert {:ok, %{version: "1.0.0"}} =
             run(:release_api_definition, %{name: "Shop", version: "1.0.0"}, ctx)

    assert {:ok, %{revision: 1, changed_since_newest: false, changes: []}} =
             run(:list_api_definition_releases, %{name: "Shop"}, ctx)

    # Only the schema changes: the definition keeps its revision.
    with_pattern =
      String.replace(@openapi_30, "note: {type: string, nullable: true}", """
      note: {type: string, nullable: true, pattern: "^[a-z]+$"}\
      """)

    assert {:ok, _imported} =
             run(:import_api_definition, %{name: "Shop", text: with_pattern}, ctx)

    assert {:ok,
            %{
              revision: 1,
              releases: [%{revision: 1}],
              changed_since_newest: true,
              changes: ["schema shop/Order changed (revision 1 → 2)"]
            }} = run(:list_api_definition_releases, %{name: "Shop"}, ctx)
  end

  test "a release is made the Active version, which the list and the releases show", ctx do
    assert {:ok, _imported} =
             run(
               :import_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], text: @openapi_30},
               ctx
             )

    assert {:ok, %{api_definitions: [%{active_version: nil, releases: []}]}} =
             run(:list_api_definitions, %{}, ctx)

    # Not a release of it: refused, nothing changes.
    assert {:error, error} =
             run(:make_api_definition_version_active, %{name: "Shop", version: "1.0.0"}, ctx)

    assert Exception.message(error) =~ "no release 1.0.0"

    assert {:ok, _release} = run(:release_api_definition, %{name: "Shop", version: "1.0.0"}, ctx)
    assert {:ok, _release} = run(:release_api_definition, %{name: "Shop", version: "1.1.0"}, ctx)

    # Released but none Active: the list names the releases, so an agent
    # does not read the nil Active version as "nothing released".
    assert {:ok, %{api_definitions: [%{active_version: nil, releases: ["1.1.0", "1.0.0"]}]}} =
             run(:list_api_definitions, %{}, ctx)

    # Without release control live traffic reads the Active version at once.
    assert {:ok, %{name: "Shop", active_version: "1.0.0", live_version: "1.0.0"}} =
             run(:make_api_definition_version_active, %{name: "Shop", version: "1.0.0"}, ctx)

    assert {:ok, %{api_definitions: [%{active_version: "1.0.0", live_version: "1.0.0"}]}} =
             run(:list_api_definitions, %{}, ctx)

    assert {:ok, %{active_version: "1.0.0", live_version: "1.0.0"}} =
             run(:get_api_definition, %{name: "Shop"}, ctx)

    assert {:ok, %{active_version: "1.0.0"}} =
             run(:list_api_definition_releases, %{name: "Shop"}, ctx)
  end

  test "a document is inferred from the recorded traffic, and a definition checked against it",
       ctx do
    {:ok, _pid} = AlterneraProxy.SettingsCache.start_test_instance(self())
    AlterneraProxy.SettingsCache.update_tenant_settings_sync(ctx.tenant.id, ctx.tenant)

    AlterneraProxy.ListFixtures.create_http_exchange(ctx.tenant, %{
      method: "GET",
      url: "https://#{@host}/orders/1",
      status_code: 200,
      response_text_body: ~s({"id": 1}),
      response_storage_type: :inline_text,
      response_content_type: "application/json"
    })

    failing =
      AlterneraProxy.ListFixtures.create_http_exchange(ctx.tenant, %{
        method: "GET",
        url: "https://#{@host}/orders/2",
        status_code: 500
      })

    assert {:ok, %{source: inferred, summary: %{requests: 2, operations: 1}}} =
             run(:infer_api_definition, %{title: "Shop", hosts: [@host]}, ctx)

    assert [path] = Map.keys(YamlElixir.read_from_string!(inferred)["paths"])
    assert path =~ ~r{^/orders/\{[a-zA-Z]+\}$}

    # Nothing was saved.
    assert {:ok, %{count: 0}} = run(:list_api_definitions, %{}, ctx)

    {:ok, _saved} =
      run(
        :save_api_definition,
        %{
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders/{id}:
              get:
                parameters:
                  - {name: id, in: path, required: true}
                responses:
                  "200": {description: ok}
          """
        },
        ctx
      )

    assert {:ok, report} = run(:check_api_definition_traffic, %{name: "Shop"}, ctx)
    assert [operation] = report.operations
    assert operation.key == "GET /orders/{id}"
    assert operation.drift?

    assert operation.statuses == [
             %{status: 500, count: 1, exchanges: [to_string(failing.id)]}
           ]

    # The answer goes out as JSON.
    assert {:ok, _json} = Jason.encode(report)

    assert {:error, error} = run(:infer_api_definition, %{title: "Shop"}, ctx)
    assert Exception.message(error) =~ "Give hosts or a reverse_site_id"
  end

  test "a refused import says why and saves nothing", ctx do
    assert {:error, error} =
             run(
               :import_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], text: "openapi: 2.0"},
               ctx
             )

    assert Exception.message(error) =~ "not OpenAPI 3.0 or 3.1"
    assert {:ok, %{count: 0}} = run(:list_api_definitions, %{}, ctx)
  end

  test "a base path: generate strips it, save and drift keep it, an empty text clears it",
       ctx do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Get order",
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/v1/orders/{id}"}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      authorize?: false
    )
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    assert {:ok, %{source: source, skipped: [], base_path: "/v1"}} =
             run(
               :generate_api_definition,
               %{title: "Shop", hosts: [@host], base_path: "v1/"},
               ctx
             )

    assert Map.keys(YamlElixir.read_from_string!(source)["paths"]) == ["/orders/{id}"]

    assert {:ok, %{created: true, base_path: "/v1"}} =
             run(
               :save_api_definition,
               %{
                 name: "Shop",
                 namespace: "shop",
                 hosts: [@host],
                 base_path: "v1/",
                 source: source
               },
               ctx
             )

    assert {:ok, %{base_path: "/v1", operations: [%{link: :one_to_one}]}} =
             run(:get_api_definition_drift, %{name: "Shop"}, ctx)

    assert {:error, error} =
             run(:save_api_definition, %{name: "Shop", base_path: "/v1/{version}"}, ctx)

    assert inspect(error) =~ "plain segments"

    assert {:ok, %{base_path: nil}} =
             run(:save_api_definition, %{name: "Shop", base_path: ""}, ctx)
  end

  test "drift says which undescribed pipelines can be added, and add saves them", ctx do
    create = fn name, conditions ->
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
    end

    orders =
      create.("List orders", [
        %{"type" => "method", "operator" => "equals", "value" => "GET"},
        %{"type" => "path", "operator" => "template", "pattern" => "/orders"}
      ])

    health =
      create.("Health", [%{"type" => "path", "operator" => "starts_with", "pattern" => "/health"}])

    source = "openapi: 3.1.0\ninfo:\n  title: Shop  # kept\n  version: '1'\npaths: {}\n"

    assert {:ok, %{created: true}} =
             run(
               :save_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], source: source},
               ctx
             )

    assert {:ok, %{undocumented: undocumented}} =
             run(:get_api_definition_drift, %{name: "Shop"}, ctx)

    assert %{addable: true} = Enum.find(undocumented, &(&1.id == orders.id))

    assert %{addable: "it has no path template or exact path"} =
             Enum.find(undocumented, &(&1.id == health.id))

    assert {:ok, %{added: ["GET /orders"], revision: 2}} =
             run(:add_pipeline_to_api_definition, %{name: "Shop", pipeline_id: orders.id}, ctx)

    assert {:ok, %{source: saved}} = run(:get_api_definition, %{name: "Shop"}, ctx)
    assert saved =~ "title: Shop  # kept"
    assert saved =~ "operationId: List orders"

    assert {:error, error} =
             run(:add_pipeline_to_api_definition, %{name: "Shop", pipeline_id: orders.id}, ctx)

    assert inspect(error) =~ "already has GET /orders"
  end

  test "drift fixes are listed, previewed and applied", ctx do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Read order",
          host_pattern: @host,
          priority: 100,
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "GET"},
            %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    source = """
    openapi: 3.1.0
    info: {title: Shop, version: "1"}
    paths:
      /orders/{id}:
        get:
          operationId: getOrder  # kept
          summary: Reads one order
          parameters:
            - {name: id, in: path, required: true}
          responses:
            "200": {description: ok}
    """

    assert {:ok, %{created: true}} =
             run(
               :save_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], source: source},
               ctx
             )

    assert {:ok, %{fixes: fixes}} = run(:get_api_definition_drift_fixes, %{name: "Shop"}, ctx)
    name = Enum.find(fixes, &(&1.fact == :name))
    summary = Enum.find(fixes, &(&1.fact == :summary))
    assert name.operation == "GET /orders/{id}"

    assert %{side: :pipeline, pipeline: %{name: "Read order"}} =
             Enum.find(summary.options, &(&1.side == :pipeline))

    refute Enum.any?(fixes, fn fix -> Enum.any?(fix.options, &Map.has_key?(&1, :edit)) end)

    ids = [
      Enum.find(name.options, &(&1.side == :definition)).id,
      Enum.find(summary.options, &(&1.side == :pipeline)).id
    ]

    assert {:ok, %{applied: ^ids, skipped: [], definition: %{diff: diff}, pipelines: checked}} =
             run(:check_api_definition_drift_fixes, %{name: "Shop", fix_ids: ids}, ctx)

    assert Enum.any?(diff, &(&1 =~ "operationId: Read order"))
    assert [%{diff: lines}] = checked.pipelines
    assert Enum.any?(lines, &(&1 =~ "Reads one order"))

    assert {:ok, %{source: ^source}} = run(:get_api_definition, %{name: "Shop"}, ctx)

    assert {:ok, %{applied: ^ids, api_definition: %{revision: 2}}} =
             run(:apply_api_definition_drift_fixes, %{name: "Shop", fix_ids: ids}, ctx)

    assert {:ok, %{source: saved}} = run(:get_api_definition, %{name: "Shop"}, ctx)
    assert saved =~ "operationId: Read order"

    assert Ash.get!(Pipeline, pipeline.id, tenant: ctx.tenant.id, authorize?: false).description ==
             "Reads one order"

    assert {:ok, %{fixes: []}} = run(:get_api_definition_drift_fixes, %{name: "Shop"}, ctx)

    # A fix applied already is no longer offered: skipped, nothing saved.
    assert {:ok, %{applied: [], skipped: [%{reason: reason}, _]}} =
             run(:apply_api_definition_drift_fixes, %{name: "Shop", fix_ids: ids}, ctx)

    assert reason =~ "no longer offered"
  end

  test "a log viewer previews drift fixes but cannot apply them", ctx do
    viewer = %{ctx | actor: TestHelpers.member_with_key(ctx.tenant, :log_viewer)}

    assert {:ok, %{created: true}} =
             run(
               :save_api_definition,
               %{
                 name: "Shop",
                 namespace: "shop",
                 hosts: [@host],
                 source: "openapi: 3.1.0\ninfo: {title: Shop, version: '1'}\npaths: {}\n"
               },
               ctx
             )

    assert {:ok, %{fixes: []}} = run(:get_api_definition_drift_fixes, %{name: "Shop"}, viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             run(:apply_api_definition_drift_fixes, %{name: "Shop", fix_ids: []}, viewer)
  end

  test "generate, save, drift and versions", ctx do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Get order",
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      authorize?: false
    )
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    assert {:ok, %{source: source, skipped: []}} =
             run(:generate_api_definition, %{title: "Shop", hosts: [@host]}, ctx)

    document = YamlElixir.read_from_string!(source)
    assert document["paths"]["/orders/{id}"]["get"]["operationId"] == "Get order"

    assert {:ok, %{created: true, id: id, revision: 1}} =
             run(
               :save_api_definition,
               %{name: "Shop", namespace: "shop", hosts: [@host], source: source},
               ctx
             )

    assert {:ok, %{operations: [operation], undocumented: []}} =
             run(:get_api_definition_drift, %{name: "Shop"}, ctx)

    assert operation.operation == "GET /orders/{id}"
    assert operation.link == :one_to_one
    refute operation.drift

    # Facts both sides state alike are named, without their values.
    assert :name in operation.same
    assert :path_params in operation.same
    refute Enum.any?(operation.facts, &(&1.fact in operation.same))
    assert Enum.all?(operation.facts, &(&1.status != :same or is_binary(&1[:note])))

    changed = String.replace(source, "version: '1'", "version: '2'")
    assert changed != source

    assert {:ok, %{created: false, revision: 2}} =
             run(:save_api_definition, %{name: "Shop", source: changed}, ctx)

    assert {:ok, %{count: 2, versions: [newer, older]}} =
             run(VersionTools, :list_api_definition_versions, %{api_definition_id: id}, ctx)

    assert {:ok, %{changed: diff}} =
             run(
               VersionTools,
               :compare_versions,
               %{version_a_id: older.id, version_b_id: newer.id, resource_type: "api_definition"},
               ctx
             )

    assert inspect(diff) =~ "document"
  end
end
