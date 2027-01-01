defmodule Alternera.Pipelines.ApiDefinitions.ValidateApiStepTest do
  @moduledoc """
  A Validate API definition step as the proxy serves it
  (`ApiDefinitions.StepSettings`): the save check of the name, the
  definition read when the pipeline is prepared (the stored one, or the
  active release's pin under release control), a preview run against it,
  and what Drift makes of the step.
  """

  use Alternera.DataCase, async: true

  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiDefinitions.Drift
  alias Alternera.Pipelines.ApiDefinitions.StepSettings
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Schema
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers

  @host "shop.example.com"
  @order %{"type" => "object", "required" => ["sku"]}

  @paths %{
    "/orders" => %{
      "post" => %{
        "parameters" => [
          %{"name" => "dry", "in" => "query", "schema" => %{"type" => "boolean"}}
        ],
        "requestBody" => %{
          "required" => true,
          "content" => %{"application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}}
        },
        "responses" => %{
          "201" => %{
            "description" => "created",
            "content" => %{"application/json" => %{"schema" => %{"type" => "object"}}}
          }
        }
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

    {:ok, tenant: tenant, user: user}
  end

  defp definition!(ctx, name \\ "Shop", paths \\ @paths) do
    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          namespace: String.downcase(name),
          hosts: [@host],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => name, "version" => "1"},
            "paths" => paths
          }
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    definition
  end

  defp step(settings),
    do: %{"id" => "check", "plugin" => "validate_api", "settings" => settings}

  defp create_pipeline(ctx, before, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "Create order",
          host_pattern: @host,
          priority: 100,
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "POST"},
            %{"type" => "path", "operator" => "template", "pattern" => "/v1/orders"}
          ],
          before: before,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create(tenant: ctx.tenant.id)
  end

  defp prepared(steps, identity) do
    %{id: "p", name: "p", on_receive: steps, on_send: [], on_error: []}
    |> Runner.prepare_pipeline(Map.merge(%{pipeline_id: "p", pipeline_name: "p"}, identity))
    |> inspect(limit: :infinity, printable_limit: :infinity)
  end

  describe "a save" do
    test "refuses a name no definition has, and a step with no name", ctx do
      definition!(ctx)

      assert {:ok, _pipeline} = create_pipeline(ctx, [step(%{"api_definition" => "Shop"})])

      assert {:error, error} = create_pipeline(ctx, [step(%{"api_definition" => "Nope"})])
      assert Exception.message(error) =~ "api_definition: there is no API definition named Nope"

      assert {:error, error} = create_pipeline(ctx, [step(%{})])
      assert Exception.message(error) =~ "api_definition is required"
    end

    test "of an import checks only that the step names one", ctx do
      lists = %{before: [step(%{"api_definition" => "Not yet"})]}

      assert StepSettings.step_errors(lists, ctx.tenant.id, true) == []

      assert [{:before, message}] = StepSettings.step_errors(lists, ctx.tenant.id, false)
      assert message =~ "there is no API definition named Not yet"
    end
  end

  describe "a definition a step names" do
    test "cannot be deleted or renamed; another save of it can", ctx do
      definition = definition!(ctx)
      {:ok, _pipeline} = create_pipeline(ctx, [step(%{"api_definition" => "Shop"})])
      opts = [actor: ctx.user, tenant: ctx.tenant.id]

      assert {:error, error} = ApiDefinition.destroy(definition, opts)
      assert Exception.message(error) =~ "Shop cannot be deleted while it is in use by"
      assert Exception.message(error) =~ "Create order (step check)"

      assert {:error, error} = ApiDefinition.update(definition, %{name: "Shop API"}, opts)
      assert Exception.message(error) =~ "Shop cannot be renamed while it is in use by"

      assert {:ok, saved} = ApiDefinition.update(definition, %{base_path: "/v2"}, opts)
      assert saved.name == "Shop"
    end

    test "in the released revision only cannot be deleted either", ctx do
      definition = definition!(ctx)
      {:ok, pipeline} = create_pipeline(ctx, [step(%{"api_definition" => "Shop"})])
      :ok = Revisions.pin(ctx.tenant.id, %{pipeline.id => pipeline.revision})

      # The stored pipeline drops the step; the release still runs the
      # revision that names the definition, and would fail without it.
      {:ok, saved} =
        pipeline
        |> Ash.Changeset.for_update(:update, %{before: []}, actor: ctx.user)
        |> Ash.update(tenant: ctx.tenant.id)

      from(p in "pipelines", where: p.id == type(^saved.id, Ecto.UUID))
      |> update([p], set: [released_revision: ^pipeline.revision])
      |> Repo.update_all([])

      assert {:error, error} =
               ApiDefinition.destroy(definition, actor: ctx.user, tenant: ctx.tenant.id)

      assert Exception.message(error) =~ "Create order (released, step check)"
    end

    test "unused can be deleted", ctx do
      definition = definition!(ctx)
      assert :ok = ApiDefinition.destroy(definition, actor: ctx.user, tenant: ctx.tenant.id)
    end
  end

  describe "a pipeline prepared" do
    test "reads the definition compiled, its registry schemas resolved", ctx do
      definition!(ctx)
      steps = [step(%{"api_definition" => "Shop"})]

      prepared = prepared(steps, %{tenant_id: ctx.tenant.id, schemas: :newest})
      refute prepared =~ "no API definition"
      assert prepared =~ ~s(key: "POST /orders")
      assert prepared =~ ~s("$id" => "registry:shop/Order")
    end

    test "fails the step for a definition that is gone", ctx do
      steps = [step(%{"api_definition" => "Gone"})]

      assert prepared(steps, %{tenant_id: ctx.tenant.id, schemas: :newest}) =~
               "api_definition: there is no API definition named Gone"
    end

    test "under release control reads the released revision only", ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.tenant, ctx.user)
      definition = definition!(ctx)
      steps = [step(%{"api_definition" => "Shop"})]

      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.user, [])
      {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.user)

      # Created after nothing: the release pins it.
      refute prepared(steps, %{tenant_id: ctx.tenant.id, schemas: :live}) =~
               "not in the active release"

      {:ok, _other} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Later",
            namespace: "later",
            hosts: [@host],
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Later", "version" => "1"},
              "paths" => %{}
            }
          },
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      later = [step(%{"api_definition" => "Later"})]

      assert prepared(later, %{tenant_id: ctx.tenant.id, schemas: :live}) =~
               "API definition Later is not in the active release"

      refute prepared(later, %{tenant_id: ctx.tenant.id, schemas: :newest}) =~ "not in"

      # The stored definition moves on; live traffic keeps the pin.
      {:ok, _saved} =
        ApiDefinition.update(definition, %{base_path: "/v2"},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      assert prepared(steps, %{tenant_id: ctx.tenant.id, schemas: :live}) =~ ~s(base_path: "/v1")

      assert prepared(steps, %{tenant_id: ctx.tenant.id, schemas: :newest}) =~
               ~s(base_path: "/v2")
    end
  end

  describe "a preview" do
    defp run(ctx, settings, url, body) do
      pipeline = %{
        id: "preview",
        name: "preview",
        tenant_id: ctx.tenant.id,
        host_pattern: @host,
        conditions: [],
        parameters: [],
        before: [step(settings)],
        implementation: [
          %{"id" => "answer", "plugin" => "return", "settings" => %{"value" => "accepted"}}
        ],
        after: [],
        on_error: []
      }

      exchange = %{
        id: "019a0000-0000-7000-8000-000000000002",
        tenant_id: ctx.tenant.id,
        method: "POST",
        url: url,
        request_headers: %{"content-type" => "application/json"},
        request_text_body: body,
        status_code: 201,
        response_headers: %{},
        response_text_body: ""
      }

      pipeline
      |> Preview.run(exchange, body_transformations_enabled: true, body_cap: 10_000)
      |> inspect(limit: :infinity, printable_limit: :infinity)
    end

    test "passes a request the definition gives, refuses one it does not", ctx do
      definition!(ctx)
      settings = %{"api_definition" => "Shop"}

      fits = run(ctx, settings, "https://#{@host}/v1/orders?dry=true", ~s({"sku":"a"}))

      # One at a time: the order a printed map's keys come in varies by run.
      assert fits =~ ~s(operation: "POST /orders")
      assert fits =~ "validated: true"
      assert fits =~ ~s(api_version: "draft")

      refute fits =~ ~s(type: "validation")

      body = run(ctx, settings, "https://#{@host}/v1/orders", "{}")
      assert body =~ ~s(type: "validation")
      assert body =~ "sku"

      query = run(ctx, settings, "https://#{@host}/v1/orders?dry=maybe", ~s({"sku":"a"}))
      assert query =~ ~s(type: "validation")
      assert query =~ "dry"

      unknown = run(ctx, settings, "https://#{@host}/v1/carts", ~s({"sku":"a"}))
      assert unknown =~ ~s(type: "validation")
      assert unknown =~ "status: 404"
    end
  end

  describe "readOnly and writeOnly" do
    test "a request need not send a required readOnly property", ctx do
      pet = %{
        "type" => "object",
        "required" => ["id", "name"],
        "properties" => %{
          "id" => %{"type" => "string", "readOnly" => true},
          "name" => %{"type" => "string"}
        }
      }

      paths = %{
        "/pets" => %{
          "post" => %{
            "requestBody" => %{"content" => %{"application/json" => %{"schema" => pet}}},
            "responses" => %{"201" => %{"description" => "created"}}
          }
        }
      }

      definition!(ctx, "Pets", paths)
      settings = %{"api_definition" => "Pets"}

      fits = run(ctx, settings, "https://#{@host}/v1/pets", ~s({"name":"Rex"}))

      # One at a time: the order a printed map's keys come in varies by run.
      assert fits =~ ~s(operation: "POST /pets")
      assert fits =~ "validated: true"
      assert fits =~ ~s(api_version: "draft")

      missing = run(ctx, settings, "https://#{@host}/v1/pets", ~s({"id":"p1"}))
      assert missing =~ ~s(type: "validation")
      assert missing =~ "name"
      refute missing =~ "missing id"
    end
  end

  describe "Drift" do
    test "counts the body and responses the step checks as the same", ctx do
      definition = definition!(ctx)
      {:ok, _pipeline} = create_pipeline(ctx, [step(%{"api_definition" => "Shop"})])

      {:ok, report} = Drift.report(definition)
      row = Enum.find(report.operations, &(&1.operation.key == "POST /orders"))
      assert row.link.kind == :one_to_one

      request = Enum.find(row.facts, &(&1.fact == :request_body))
      assert request.status == :same
      assert request.note =~ "Validate API definition step checks it against this definition"
    end

    test "says so when the step checks against another definition", ctx do
      definition = definition!(ctx)
      definition!(ctx, "Other", %{})
      {:ok, _pipeline} = create_pipeline(ctx, [step(%{"api_definition" => "Other"})])

      {:ok, report} = Drift.report(definition)
      row = Enum.find(report.operations, &(&1.operation.key == "POST /orders"))

      request = Enum.find(row.facts, &(&1.fact == :request_body))
      assert request.status == :differs
      assert request.note =~ "against API definition Other"
    end

    test "states no fact of a body the definition does not give", ctx do
      paths = %{"/ping" => %{"get" => %{"responses" => %{"204" => %{"description" => "up"}}}}}
      definition = definition!(ctx, "Ping", paths)
      definition!(ctx, "Other", %{})

      {:ok, _pipeline} =
        create_pipeline(ctx, [step(%{"api_definition" => "Other"})], %{
          name: "Ping",
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "GET"},
            %{"type" => "path", "operator" => "template", "pattern" => "/v1/ping"}
          ]
        })

      {:ok, report} = Drift.report(definition)
      row = Enum.find(report.operations, &(&1.operation.key == "GET /ping"))
      assert row.link.kind == :one_to_one
      refute Enum.find(row.facts, &(&1.fact == :request_body))
      refute Enum.find(row.facts, &(&1.fact == :responses))
    end
  end

  describe "a value a Configuration step fills" do
    # `Runner.Fill` re-inits a filled step. It must do so over the settings
    # the step was prepared with, the definition the step names read, not
    # the bare name, or the step checks nothing ("was not read").
    test "re-inits over the definition the step names, read", ctx do
      definition!(ctx, "Orders", %{
        "/orders" => %{
          "get" => %{
            "responses" => %{
              "200" => %{
                "description" => "the orders",
                "content" => %{"application/json" => %{"schema" => %{"type" => "array"}}}
              }
            }
          }
        }
      })

      configure = %{
        "id" => "settings",
        "plugin" => "configuration",
        "settings" => %{"plugins" => %{"validate_api" => %{"response_check" => "run"}}}
      }

      check = %{
        "id" => "check-response",
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Orders"}
      }

      pipeline =
        Runner.prepare_pipeline(
          %{id: "p", name: "p", priority: 100, on_receive: [configure], on_send: [check]},
          %{tenant_id: ctx.tenant.id, pipeline_id: "p", pipeline_name: "p"}
        )

      request = %{
        id: "exch-1",
        method: "GET",
        host: @host,
        url: "http://#{@host}/v1/orders",
        path: "/v1/orders",
        headers: %{},
        tenant_id: ctx.tenant.id
      }

      {next, applied, _continue?} = Runner.cascade_step(pipeline, request)
      {request, applied} = Runner.finish_cascade(next, [applied])

      # A media type the operation does not list fails on the head run.
      response = %{status: 200, headers: %{"content-type" => "text/plain"}}
      head = Runner.run_response(applied, response, Runner.exchange(request))

      assert %{outcome: :failed, error: error} =
               head.outcomes |> List.flatten() |> Enum.find(&(&1.id == "check-response"))

      assert error =~ "does not match API definition Orders"
      assert error =~ "no text/plain body"
      refute error =~ "was not read"
    end
  end
end
