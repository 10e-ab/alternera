defmodule AlterneraProxy.Pipelines.ApiDefinitions.DriftTest do
  @moduledoc """
  The drift report (`ApiDefinitions.Drift`) and generation
  (`ApiDefinitions.Generate`) over real pipelines: which pipelines an
  operation reaches through the matcher, one-to-one against covered links,
  the facts compared, what is not a contract and why, undocumented
  pipelines, and a document written from the pipelines.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.Generate
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"
  @order %{"type" => "object", "required" => ["id"]}

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    {:ok, _schema} =
      Schema.create(%{tenant_id: tenant.id, name: "shop/Order", body: @order},
        actor: user,
        tenant: tenant.id
      )

    {:ok, tenant: tenant, user: user}
  end

  defp validate(direction, schema, extra \\ %{}) do
    %{
      "id" => "check-#{direction}",
      "plugin" => "validate",
      "settings" => Map.merge(%{"schema" => schema}, extra)
    }
  end

  defp pipeline!(ctx, name, conditions, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp method(m), do: %{"type" => "method", "operator" => "equals", "value" => m}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}

  defp definition!(ctx, paths, attrs \\ %{}) do
    {:ok, definition} =
      %{
        tenant_id: ctx.tenant.id,
        name: "Shop",
        namespace: "shop",
        hosts: [@host],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => "Shop", "version" => "1"},
          "paths" => paths
        }
      }
      |> Map.merge(attrs)
      |> ApiDefinition.create(actor: ctx.user, tenant: ctx.tenant.id)

    definition
  end

  defp row(report, key), do: Enum.find(report.operations, &(&1.operation.key == key))
  defp fact(row, key), do: Enum.find(row.facts, &(&1.fact == key))

  @get_order %{
    "get" => %{
      "operationId" => "Get order",
      "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
      "responses" => %{
        "200" => %{
          "description" => "ok",
          "content" => %{"application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}}
        }
      }
    }
  }

  test "a one-to-one link with matching facts shows no drift", ctx do
    auth =
      pipeline!(ctx, "Auth", [], %{
        priority: 10,
        implementation: [%{"id" => "continue", "type" => "continue"}]
      })

    endpoint =
      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
        after: [
          validate("response", nil, %{"schemas" => %{"200" => %{"$ref" => "registry:shop/Order"}}})
          |> Map.update!("settings", &Map.delete(&1, "schema"))
        ]
      })

    definition = definition!(ctx, %{"/orders/{id}" => @get_order})
    {:ok, report} = Drift.report(definition)

    row = row(report, "GET /orders/{id}")
    assert row.link.kind == :one_to_one
    assert Enum.map(row.link.chain, & &1.id) == [auth.id, endpoint.id]
    assert fact(row, :path_params).status == :same
    assert fact(row, :responses).status == :same
    assert fact(row, :name).status == :same
    refute row.drift?
    assert report.undocumented == []
  end

  test "differences, a covered link, a Validate that is no contract and undocumented pipelines",
       ctx do
    pipeline!(ctx, "Orders", [method("GET"), template("/orders/{order_id}")], %{
      before: [validate("request", @order, %{"on_invalid" => "continue"})]
    })

    pipeline!(ctx, "Any line", [template("/lines/{id}")])
    stray = pipeline!(ctx, "Stray", [method("GET"), template("/stray")])

    paths = %{
      "/orders/{id}" =>
        put_in(@get_order, ["get", "requestBody"], %{
          "content" => %{"application/json" => %{"schema" => @order}}
        }),
      "/lines/{id}" => %{"delete" => %{"responses" => %{"204" => %{"description" => "gone"}}}},
      "/missing" => %{"post" => %{"responses" => %{}}}
    }

    {:ok, report} = Drift.report(definition!(ctx, paths))

    orders = row(report, "GET /orders/{id}")
    assert orders.link.kind == :one_to_one
    assert fact(orders, :path_params).status == :differs
    assert fact(orders, :name).status == :differs
    request = fact(orders, :request_body)
    assert request.status == :definition_only
    assert request.note =~ "On mismatch: Continue"

    lines = row(report, "DELETE /lines/{id}")
    assert lines.link.kind == :covered
    assert lines.link.reasons == ["it matches every method"]

    missing = row(report, "POST /missing")
    assert missing.link.kind == :not_implemented
    assert missing.drift?

    assert Enum.map(report.undocumented, & &1.id) == [stray.id]
  end

  test "the live side reads the released pipelines and the released definition", ctx do
    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    definition = definition!(ctx, %{"/orders/{id}" => @get_order})

    # Without release control the live side is what is stored. (The
    # definition took over the schema library its schema made, so its
    # revision is past 1.)
    {:ok, report} = Drift.report(definition, side: :live)
    assert report.revision == definition.revision
    assert row(report, "GET /orders/{id}").link.kind == :one_to_one
    refute Releases.control?(ctx.tenant.id)
  end

  test "generate writes an operation per pipeline from its endpoint's facts", ctx do
    pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
      description: "Reads one order",
      before: [validate("request", %{"$ref" => "registry:shop/Order"})]
    })

    pipeline!(ctx, "No template", [method("GET")])

    {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)
    {document, skipped} = Generate.document("Shop", [@host], pipelines, ctx.tenant.id)

    operation = document["paths"]["/orders/{id}"]["get"]
    assert operation["operationId"] == "Get order"
    assert operation["summary"] == "Reads one order"
    assert [%{"name" => "id", "in" => "path"}] = operation["parameters"]

    assert operation["requestBody"]["content"]["application/json"]["schema"] ==
             %{"$ref" => "registry:shop/Order"}

    assert [%{name: "No template", reason: "it has no path template or exact path"}] = skipped
  end

  test "a pipeline seeded from an operation matches it one-to-one", ctx do
    definition = definition!(ctx, %{"/orders/{id}" => @get_order})
    {:ok, report} = Drift.report(definition)
    operation = row(report, "GET /orders/{id}").operation

    value = PipelineSeed.seed_value(definition.id, operation)
    {:ok, seeded} = PipelineSeed.pipeline(value, ctx.tenant.id, ctx.user)

    assert seeded.name == "Get order"
    assert seeded.host_pattern == @host

    saved =
      pipeline!(ctx, seeded.name, seeded.conditions, %{implementation: seeded.implementation})

    {:ok, report} = Drift.report(definition)
    row = row(report, "GET /orders/{id}")
    assert row.link.kind == :one_to_one
    assert row.link.endpoint.id == saved.id

    assert {:error, _} =
             PipelineSeed.pipeline("#{definition.id} POST /nope", ctx.tenant.id, ctx.user)
  end

  describe "bodies across the chain" do
    defp continue_pipeline!(ctx, name, priority, attrs) do
      pipeline!(
        ctx,
        name,
        [],
        Map.merge(
          %{priority: priority, implementation: [%{"id" => "continue", "type" => "continue"}]},
          attrs
        )
      )
    end

    defp by_status(schemas) do
      validate("response", nil, %{"schemas" => schemas})
      |> Map.update!("settings", &Map.delete(&1, "schema"))
    end

    defp script(id),
      do: %{"id" => id, "plugin" => "script", "settings" => %{"source" => "return nil"}}

    @order_ref %{"$ref" => "registry:shop/Order"}

    test "a wrapper's response check counts, after a wrapper that builds the body", ctx do
      checker =
        continue_pipeline!(ctx, "Check", 10, %{after: [by_status(%{"200" => @order_ref})]})

      _builder = continue_pipeline!(ctx, "Build", 20, %{after: [script("build")]})
      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders/{id}" => @get_order}))

      row = row(report, "GET /orders/{id}")
      responses = fact(row, :responses)
      assert responses.status == :same
      assert responses.note == "checked by pipeline #{checker.name}'s Validate JSON"
      refute row.drift?
    end

    test "the check nearest the client wins over the endpoint's", ctx do
      continue_pipeline!(ctx, "Check", 10, %{after: [by_status(%{"200" => @order})]})

      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
        after: [by_status(%{"200" => @order_ref})]
      })

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders/{id}" => @get_order}))

      assert fact(row(report, "GET /orders/{id}"), :responses).status == :differs
    end

    test "a wrapper that changes the body voids the check behind it", ctx do
      changer = continue_pipeline!(ctx, "Reshape", 10, %{after: [script("reshape")]})

      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
        after: [by_status(%{"200" => @order_ref})]
      })

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders/{id}" => @get_order}))

      responses = fact(row(report, "GET /orders/{id}"), :responses)
      assert responses.status == :definition_only

      assert responses.note =~
               "pipeline #{changer.name} changes the body between it and the client"
    end

    test "the request body is read from the outermost Before inwards", ctx do
      continue_pipeline!(ctx, "Check request", 10, %{before: [validate("request", @order)]})

      pipeline!(ctx, "Create order", [method("POST"), template("/orders")], %{
        before: [validate("request", %{"type" => "string"})]
      })

      post = %{
        "post" => %{
          "requestBody" => %{"content" => %{"application/json" => %{"schema" => @order}}},
          "responses" => %{}
        }
      }

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders" => post}))

      request = fact(row(report, "POST /orders"), :request_body)
      assert request.status == :same
      assert request.note =~ "Check request"
    end

    test "a wrapper's Script that only sets a variable leaves the checks behind it", ctx do
      context = %{
        "id" => "context",
        "plugin" => "script",
        "settings" => %{
          "source" => "return req.method",
          "target" => %{"in" => "vars", "name" => "seen"}
        }
      }

      continue_pipeline!(ctx, "Context", 10, %{
        before: [context],
        after: [%{context | "id" => "context-out"}]
      })

      pipeline!(ctx, "Create order", [method("POST"), template("/orders")], %{
        before: [validate("request", @order)],
        after: [by_status(%{"200" => @order_ref})]
      })

      post = %{
        "post" => %{
          "requestBody" => %{"content" => %{"application/json" => %{"schema" => @order}}},
          "responses" => %{
            "200" => %{
              "description" => "ok",
              "content" => %{"application/json" => %{"schema" => @order_ref}}
            }
          }
        }
      }

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders" => post}))

      row = row(report, "POST /orders")
      assert fact(row, :request_body).status == :same
      assert fact(row, :responses).status == :same
      refute row.drift?
    end

    test "a request changed before it reaches the endpoint's check is no contract", ctx do
      continue_pipeline!(ctx, "Reshape", 10, %{before: [script("reshape")]})

      pipeline!(ctx, "Create order", [method("POST"), template("/orders")], %{
        before: [validate("request", @order)]
      })

      post = %{
        "post" => %{
          "requestBody" => %{"content" => %{"application/json" => %{"schema" => @order}}},
          "responses" => %{}
        }
      }

      {:ok, report} = Drift.report(definition!(ctx, %{"/orders" => post}))

      request = fact(row(report, "POST /orders"), :request_body)
      assert request.status == :definition_only
      assert request.note =~ "pipeline Reshape changes the body between it and the client"
    end
  end

  describe "a base path" do
    test "puts the operations' paths after it and keeps the API to the pipelines under it",
         ctx do
      endpoint = pipeline!(ctx, "Get order", [method("GET"), template("/v1/orders/{id}")])
      # Matches any path: it can answer under /v1 too.
      catch_all = pipeline!(ctx, "Not found", [], %{priority: 900})
      _other_api = pipeline!(ctx, "Other API", [method("GET"), template("/v2/orders/{id}")])
      _outside = pipeline!(ctx, "Health", [method("GET"), template("/health")])
      under = pipeline!(ctx, "Ping", [method("GET"), template("/v1/ping")])

      definition = definition!(ctx, %{"/orders/{id}" => @get_order}, %{base_path: "v1/"})
      assert definition.base_path == "/v1"

      {:ok, report} = Drift.report(definition)
      assert report.base_path == "/v1"

      row = row(report, "GET /orders/{id}")
      assert row.link.kind == :one_to_one
      assert row.link.endpoint.id == endpoint.id

      assert Enum.map(report.undocumented, & &1.id) |> Enum.sort() ==
               Enum.sort([catch_all.id, under.id])
    end

    test "is refused when it is not a plain path", ctx do
      assert {:error, error} =
               ApiDefinition.create(
                 %{
                   tenant_id: ctx.tenant.id,
                   name: "Shop",
                   namespace: "shop",
                   hosts: [@host],
                   base_path: "/v1/{version}",
                   document: %{
                     "openapi" => "3.1.0",
                     "info" => %{"title" => "S", "version" => "1"}
                   }
                 },
                 actor: ctx.user,
                 tenant: ctx.tenant.id
               )

      assert Exception.message(error) =~ "plain segments"
    end

    test "generate writes the paths under it without it and skips the rest", ctx do
      pipeline!(ctx, "Get order", [method("GET"), template("/v1/orders/{id}")])
      pipeline!(ctx, "Root", [method("GET"), template("/v1")])
      pipeline!(ctx, "Other API", [method("GET"), template("/v2/orders")])
      pipeline!(ctx, "Wide", [method("GET"), template("/{api}/status")])

      {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)
      {document, skipped} = Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1")

      assert Map.keys(document["paths"]) |> Enum.sort() == ["/", "/orders/{id}"]

      assert [%{name: "Wide", reason: "its path template /{api}/status is not under /v1"}] =
               skipped
    end

    test "generate takes an exact path as a path without parameters", ctx do
      exact = %{"type" => "path", "operator" => "equals", "pattern" => "/v1/translate"}
      pipeline!(ctx, "Translate", [method("POST"), exact])

      {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)
      {document, []} = Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1")

      assert %{"operationId" => "Translate"} = document["paths"]["/translate"]["post"]
      refute Map.has_key?(document["paths"]["/translate"]["post"], "parameters")

      definition = definition!(ctx, document["paths"], %{base_path: "/v1"})
      {:ok, report} = Drift.report(definition)
      assert row(report, "POST /translate").link.kind == :one_to_one
    end

    test "an exact path beside a template still narrows the pipeline", ctx do
      exact = %{"type" => "path", "operator" => "equals", "pattern" => "/v1/orders/1"}
      pipeline = pipeline!(ctx, "Order one", [method("GET"), template("/v1/orders/{id}"), exact])

      assert %{template: "/v1/orders/{id}", other_conditions: ["path"]} =
               Contract.of(pipeline)

      exact_only = pipeline!(ctx, "Translate", [method("POST"), exact])

      assert %{template: "/v1/orders/1", other_conditions: []} =
               Contract.of(exact_only)
    end

    test "a pipeline seeded from an operation matches the path after it", ctx do
      definition = definition!(ctx, %{"/orders/{id}" => @get_order}, %{base_path: "/v1"})
      {:ok, report} = Drift.report(definition)
      operation = row(report, "GET /orders/{id}").operation

      value = PipelineSeed.seed_value(definition.id, operation)
      {:ok, seeded} = PipelineSeed.pipeline(value, ctx.tenant.id, ctx.user)

      assert %{"pattern" => "/v1/orders/{id}"} =
               Enum.find(seeded.conditions, &(&1["type"] == "path"))
    end
  end
end
