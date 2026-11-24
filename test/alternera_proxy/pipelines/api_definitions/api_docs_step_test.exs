defmodule AlterneraProxy.Pipelines.ApiDefinitions.ApiDocsStepTest do
  @moduledoc """
  A Serve API docs step as the proxy serves it (`ApiDefinitions.StepSettings`,
  `api_definition: :documents`): every definition or the listed ones, each
  one's newest release by default and the drafts on `draft`, the save
  checks and draft links of such a field, the uses that keep a listed
  definition from a rename, and a preview answering with the page, the
  examples in its documents.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks
  alias AlterneraProxy.Pipelines.ApiDefinitions.StepSettings
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Plugins.ApiDocs
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  defp document(title, path) do
    %{
      "openapi" => "3.1.0",
      "info" => %{"title" => title, "version" => "1"},
      "paths" => %{
        path => %{
          "get" => %{
            "responses" => %{
              "200" => %{
                "description" => "ok",
                "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
              }
            }
          }
        }
      }
    }
  end

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())

    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    create = fn name, namespace, base_path, path ->
      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: tenant.id,
            name: name,
            namespace: namespace,
            hosts: [@host],
            base_path: base_path,
            document: document(name, path)
          },
          actor: user,
          tenant: tenant.id
        )

      definition
    end

    orders = create.("Orders", "orders", "/v1", "/orders")
    payments = create.("Payments", "payments", "/v2", "/payments")

    {:ok, tenant: tenant, user: user, orders: orders, payments: payments}
  end

  defp resolve(ctx, settings) do
    StepSettings.resolve_settings(
      ApiDocs,
      settings,
      %{tenant_id: ctx.tenant.id, schemas: :newest},
      SchemaRegistry.lookup(ctx.tenant.id, :newest)
    )
  end

  defp names({:ok, %{"api_definitions" => %{"definitions" => documents}}}),
    do: Enum.map(documents, &{&1["name"], &1["version"]})

  defp step(settings), do: %{"id" => "docs", "plugin" => "api_docs", "settings" => settings}

  defp create_pipeline(ctx, settings, name \\ "API docs") do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: name,
        host_pattern: @host,
        priority: 100,
        conditions: [
          %{"type" => "method", "operator" => "equals", "value" => "GET"},
          %{"type" => "path", "operator" => "starts_with", "value" => "/docs"}
        ],
        before: [step(settings)],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create(tenant: ctx.tenant.id)
  end

  test "none listed and no version: each definition's newest release, the unreleased left out",
       ctx do
    assert names(resolve(ctx, %{})) == []

    {:ok, _} = Versions.release(ctx.tenant.id, ctx.orders.id, "1.0.0")
    {:ok, _} = Versions.release(ctx.tenant.id, ctx.orders.id, "1.1.0")
    assert names(resolve(ctx, %{})) == [{"Orders", "1.1.0"}]

    {:ok, _} = Versions.release(ctx.tenant.id, ctx.payments.id, "2.0.0")

    assert names(resolve(ctx, %{"api_definitions" => []})) == [
             {"Orders", "1.1.0"},
             {"Payments", "2.0.0"}
           ]

    # A range picks within it; a definition it matches no release of is left out.
    assert names(resolve(ctx, %{"api_definitions_version" => "~1.0"})) == [{"Orders", "1.0.0"}]
  end

  test "draft reads the stored definitions, each with its hosts and base path as servers", ctx do
    assert {:ok, %{"api_definitions" => %{"definitions" => [orders, payments]}}} =
             resolve(ctx, %{"api_definitions_version" => "draft"})

    assert orders["name"] == "Orders"
    assert orders["version"] == nil
    assert orders["hosts"] == [@host]
    assert orders["document"]["servers"] == [%{"url" => "/v1"}]
    assert payments["base_path"] == "/v2"
  end

  test "a schema library shows the schemas under its namespace, released and draft", ctx do
    address = %{"type" => "object", "required" => ["city"]}

    error = %{
      "type" => "object",
      "properties" => %{"line" => %{"$ref" => "registry:common/Address"}}
    }

    opts = [actor: ctx.user, tenant: ctx.tenant.id]

    {:ok, _} =
      Schema.create(%{tenant_id: ctx.tenant.id, name: "common/Address", body: address}, opts)

    {:ok, definitions} = ApiDefinition.list_for_tenant(ctx.tenant.id, opts)
    common = Enum.find(definitions, &(&1.namespace == "common"))
    {:ok, _} = Versions.release(ctx.tenant.id, common.id, "1.0.0")
    # Saved after the release: the draft has it, 1.0.0 does not.
    {:ok, _} = Schema.create(%{tenant_id: ctx.tenant.id, name: "common/Error", body: error}, opts)

    shown = fn %{"api_definitions" => [name]} = settings ->
      {:ok, %{"api_definitions" => %{"definitions" => documents}}} = resolve(ctx, settings)
      Enum.find(documents, &(&1["name"] == name))["document"]
    end

    released = shown.(%{"api_definitions" => [common.name]})
    assert released["paths"] == %{}
    assert released["components"]["schemas"] == %{"Address" => address}

    draft = shown.(%{"api_definitions" => [common.name], "api_definitions_version" => "draft"})

    assert draft["components"]["schemas"] == %{
             "Address" => address,
             "Error" => %{
               "type" => "object",
               "properties" => %{"line" => %{"$ref" => "#/components/schemas/Address"}}
             }
           }

    # A definition with operations shows only what it refers to.
    {:ok, _} = Versions.release(ctx.tenant.id, ctx.orders.id, "1.0.0")
    refute Map.has_key?(shown.(%{"api_definitions" => ["Orders"]}), "components")
  end

  test "under release control, all drafts leave out one the active release did not pin", ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
    {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])
    {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.user)

    {:ok, _later} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Later",
          namespace: "later",
          hosts: [@host],
          base_path: "/v3",
          document: document("Later", "/later")
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    live = fn settings ->
      StepSettings.resolve_settings(
        ApiDocs,
        settings,
        %{tenant_id: ctx.tenant.id, schemas: :live},
        SchemaRegistry.lookup(ctx.tenant.id, :live)
      )
    end

    {result, log} =
      ExUnit.CaptureLog.with_log(fn -> live.(%{"api_definitions_version" => "draft"}) end)

    assert names(result) == [{"Orders", nil}, {"Payments", nil}]
    refute log =~ "Later"

    # Named, it fails the step as Serve API's does.
    assert {:error, [message]} =
             live.(%{"api_definitions" => ["Later"], "api_definitions_version" => "draft"})

    assert message =~ "Later is not in the active release"
  end

  test "a definition that follows a reverse site carries the site's hostnames", ctx do
    site =
      AlterneraProxy.ReverseProxyTestHelpers.create_reverse_site!(ctx.tenant,
        hostname: "docs.site.test",
        answer_only: true
      )

    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Site API",
          namespace: "site",
          reverse_site_id: site.id,
          base_path: "/s",
          document: document("Site API", "/things")
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    assert {:ok, %{"api_definitions" => %{"definitions" => [read]}}} =
             resolve(ctx, %{
               "api_definitions" => ["Site API"],
               "api_definitions_version" => "draft"
             })

    assert read["hosts"] == ["docs.site.test"]
  end

  test "listed definitions come in the listed order; one unreleased fails the step", ctx do
    assert names(
             resolve(ctx, %{
               "api_definitions" => ["Payments", "Orders"],
               "api_definitions_version" => "draft"
             })
           ) ==
             [{"Payments", nil}, {"Orders", nil}]

    assert {:error, [message]} = resolve(ctx, %{"api_definitions" => ["Orders"]})
    assert message =~ "api_definitions: API definition Orders: no release of"

    assert {:error, [message]} = resolve(ctx, %{"api_definitions" => ["Nope"]})
    assert message =~ "there is no API definition named Nope"
  end

  test "a save checks listed names and versions", ctx do
    assert {:ok, _} = create_pipeline(ctx, %{}, "all")
    assert {:ok, _} = create_pipeline(ctx, %{"api_definitions_version" => "draft"}, "drafts")

    assert {:error, error} = create_pipeline(ctx, %{"api_definitions" => ["Nope"]}, "nope")
    assert Exception.message(error) =~ "api_definitions: there is no API definition named Nope"

    assert {:error, error} =
             create_pipeline(ctx, %{"api_definitions" => ["Orders"]}, "unreleased")

    assert Exception.message(error) =~ "api_definitions_version: no release of Orders matches *"

    assert {:error, error} =
             create_pipeline(ctx, %{"api_definitions_version" => "nonsense"}, "bad")

    assert Exception.message(error) =~ "api_definitions_version"
  end

  test "links give the newest release without a version, draft only as said", ctx do
    lists = fn settings -> %{before: [step(settings)]} end

    assert [{_label, "api_definitions", :all, "*"}] = StepSettings.links(lists.(%{}))

    assert [{_label, "api_definitions", :all, "^1"}] =
             StepSettings.links(lists.(%{"api_definitions_version" => "^1"}))

    assert [{_label, "api_definitions", :all, "draft"}] =
             StepSettings.links(lists.(%{"api_definitions_version" => "draft"}))

    assert [{_label, "api_definitions", "Orders", "draft"}] =
             StepSettings.links(
               lists.(%{"api_definitions" => ["Orders"], "api_definitions_version" => "draft"})
             )

    # A release refuses the drafts and takes the newest release without
    # asking for Active versions.
    assert DraftLinks.of(lists.(%{}), %{}, %{}) == []

    assert [message] = DraftLinks.of(lists.(%{"api_definitions_version" => "draft"}), %{}, %{})
    assert message =~ "api_definitions reads the drafts of every API definition"

    {:ok, _} =
      create_pipeline(ctx, %{
        "api_definitions" => ["Orders"],
        "api_definitions_version" => "draft"
      })

    assert {:ok, ["API docs (step docs)"]} = StepSettings.used_by(ctx.tenant.id, "Orders")
    assert {:ok, []} = StepSettings.used_by(ctx.tenant.id, "Payments")

    assert StepSettings.named_definitions(lists.(%{"api_definitions" => ["Orders"]})) == [
             "Orders"
           ]

    assert StepSettings.named_definitions(lists.(%{})) == []
  end

  test "a preview answers with the page, the definition's examples in its document", ctx do
    {:ok, _example} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: ctx.orders.id,
          operation: "GET /orders",
          key: "open-orders",
          source:
            "responses:\n  - status: '200'\n    mediaType: application/json\n    value:\n      open: 3\n"
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    pipeline = %{
      id: "preview",
      name: "preview",
      tenant_id: ctx.tenant.id,
      host_pattern: @host,
      conditions: [],
      parameters: [],
      before: [step(%{"api_definitions_version" => "draft"})],
      implementation: [%{"id" => "upstream", "type" => "upstream"}],
      after: [],
      on_error: []
    }

    exchange = %{
      id: "019a0000-0000-7000-8000-000000000004",
      tenant_id: ctx.tenant.id,
      method: "GET",
      url: "https://#{@host}/v1/docs",
      request_headers: %{"host" => @host},
      request_text_body: "",
      status_code: 200,
      response_headers: %{},
      response_text_body: ""
    }

    result =
      pipeline
      |> Preview.run(exchange, body_transformations_enabled: true, body_cap: 1_000_000)
      |> inspect(limit: :infinity, printable_limit: :infinity)

    # On /v1 of the definitions' host: Orders alone, its example in it.
    assert result =~ ~s(shown: ["Orders"])
    assert result =~ "text/html"
    assert result =~ "open-orders"
  end

  test "served/3 gives the Docs tab a definition's draft or a release", ctx do
    assert {:ok, %{"version" => nil, "document" => %{"servers" => [%{"url" => "/v1"}]}}} =
             StepSettings.served(ctx.tenant.id, "Orders", nil)

    {:ok, _} = Versions.release(ctx.tenant.id, ctx.orders.id, "1.0.0")
    assert {:ok, %{"version" => "1.0.0"}} = StepSettings.served(ctx.tenant.id, "Orders", "1.0.0")
    assert {:error, _reason} = StepSettings.served(ctx.tenant.id, "Orders", "9.0.0")
  end
end
