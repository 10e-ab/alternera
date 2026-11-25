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
  alias AlterneraProxy.Pipelines.ApiDefinitions.Parameters
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed
  alias AlterneraProxy.Pipelines.ApiDefinitions.Versions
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

  describe "a library's schema written two ways" do
    # common/Money released as 1.0.0; the shop definition refers to it
    # without a version and lists common under its dependencies.
    setup ctx do
      {:ok, _money} =
        Schema.create(%{tenant_id: ctx.tenant.id, name: "common/Money", body: @order},
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      # The schema made its namespace's library definition.
      {:ok, definitions} =
        ApiDefinition.list_for_tenant(ctx.tenant.id, actor: ctx.user, tenant: ctx.tenant.id)

      common = Enum.find(definitions, &(&1.namespace == "common"))
      {:ok, _release} = Versions.release(ctx.tenant.id, common.id, "1.0.0", actor: ctx.user)
      {:ok, common: common}
    end

    defp money_definition!(ctx, dependencies) do
      operation = %{
        "get" => %{
          "operationId" => "Get price",
          "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
          "responses" => %{
            "200" => %{
              "description" => "ok",
              "content" => %{
                "application/json" => %{"schema" => %{"$ref" => "registry:common/Money"}}
              }
            }
          }
        }
      }

      {:ok, definition} =
        ApiDefinition.create(
          %{
            tenant_id: ctx.tenant.id,
            name: "Shop",
            namespace: "shop",
            hosts: [@host],
            document:
              Map.merge(
                %{
                  "openapi" => "3.1.0",
                  "info" => %{"title" => "Shop", "version" => "1"},
                  "paths" => %{"/prices/{id}" => operation}
                },
                dependencies
              )
          },
          actor: ctx.user,
          tenant: ctx.tenant.id
        )

      definition
    end

    defp responses_status(ctx, definition, ref) do
      pipeline!(ctx, "Get price #{ref}", [method("GET"), template("/prices/{id}")], %{
        after: [
          validate("response", nil, %{"schemas" => %{"200" => %{"$ref" => ref}}})
          |> Map.update!("settings", &Map.delete(&1, "schema"))
        ]
      })

      {:ok, report} = Drift.report(definition)
      fact(row(report, "GET /prices/{id}"), :responses).status
    end

    @dependency %{"x-alternera-dependencies" => %{"common" => "^1.0"}}

    test "a range in the pipeline is the definition's dependency", ctx do
      definition = money_definition!(ctx, @dependency)
      assert responses_status(ctx, definition, "registry:common/Money@^1.0") == :same
    end

    test "the exact release the dependency picks is the same too", ctx do
      definition = money_definition!(ctx, @dependency)
      assert responses_status(ctx, definition, "registry:common/Money@1.0.0") == :same
    end

    test "a range that picks another release differs", ctx do
      {:ok, _release} = Versions.release(ctx.tenant.id, ctx.common.id, "2.0.0", actor: ctx.user)

      definition =
        money_definition!(ctx, %{"x-alternera-dependencies" => %{"common" => "^2.0"}})

      assert responses_status(ctx, definition, "registry:common/Money@^1.0") == :differs
    end

    test "without the dependency the definition reads the stored schema", ctx do
      definition = money_definition!(ctx, %{})
      assert responses_status(ctx, definition, "registry:common/Money@^1.0") == :differs
    end

    test "draft is the stored schema, as no version is", ctx do
      definition = money_definition!(ctx, %{})
      assert responses_status(ctx, definition, "registry:common/Money@draft") == :same
    end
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
            },
            # What the request check answers a body that does not match.
            "400" => %{"description" => "not an order"}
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

    test "generate with only: writes those pipelines alone", ctx do
      order = pipeline!(ctx, "Get order", [method("GET"), template("/v1/orders/{id}")])
      pipeline!(ctx, "List orders", [method("GET"), template("/v1/orders")])
      pipeline!(ctx, "Wide", [method("GET"), template("/{api}/status")])

      {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)

      {document, []} =
        Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1", only: [order.id])

      assert Map.keys(document["paths"]) == ["/orders/{id}"]
    end

    test "generate with only: writes a picked pipeline from its own facts", ctx do
      # A header condition keeps the made-up request out of its chain:
      # every pipeline's Generate finds no endpoint and writes nothing.
      header = %{"type" => "header", "name" => "X-Tenant", "operator" => "exists"}
      picked = pipeline!(ctx, "Tenant orders", [method("GET"), template("/v1/orders"), header])

      {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)
      {all, []} = Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1")
      assert all["paths"] == %{}

      {document, []} =
        Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1", only: [picked.id])

      assert %{"operationId" => "Tenant orders"} = document["paths"]["/orders"]["get"]
    end

    test "generate with only: says why a picked pipeline gives nothing", ctx do
      private = pipeline!(ctx, "Hidden", [method("GET"), template("/v1/a")], %{private: true})

      elsewhere =
        pipeline!(ctx, "Elsewhere", [method("GET"), template("/v1/b")], %{
          host_pattern: "other.test"
        })

      outside = pipeline!(ctx, "Outside", [method("GET"), template("/v2/c")])

      {:ok, pipelines, []} = Releases.served(ctx.tenant.id, :saved)

      {document, skipped} =
        Generate.document("Shop", [@host], pipelines, ctx.tenant.id, "/v1",
          only: [private.id, elsewhere.id, outside.id, Ecto.UUID.generate()]
        )

      assert document["paths"] == %{}

      assert [
               %{name: "Hidden", reason: "it is private"},
               %{name: "Elsewhere", reason: "it does not answer the definition's hosts"},
               %{name: "Outside", reason: "its path is not under /v1"},
               %{reason: "it is not a saved pipeline"}
             ] = skipped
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

  describe "what the chain answers" do
    defp respond(id, settings), do: %{"id" => id, "plugin" => "respond", "settings" => settings}

    defp get_order(responses),
      do: %{"/orders/{id}" => put_in(@get_order, ["get", "responses"], responses)}

    defp ok_response,
      do: %{
        "description" => "ok",
        "content" => %{"application/json" => %{"schema" => %{"$ref" => "registry:shop/Order"}}}
      }

    defp answering!(ctx, steps, attrs \\ %{}) do
      pipeline!(
        ctx,
        "Get order",
        [method("GET"), template("/orders/{id}")],
        Map.merge(%{implementation: steps}, attrs)
      )
    end

    defp answers(ctx, paths) do
      {:ok, report} = Drift.report(definition!(ctx, paths))
      row = row(report, "GET /orders/{id}")
      {row, fact(row, :answers)}
    end

    test "a literal status the definition does not list is drift", ctx do
      answering!(ctx, [
        respond("limit", %{"status" => 429, "body" => ""}),
        respond("ok", %{
          "status" => 200,
          "content_type" => "application/json",
          "body" => ~s({"id": 1})
        })
      ])

      {row, answers} = answers(ctx, get_order(%{"200" => ok_response()}))

      assert answers.status == :pipeline_only
      assert answers.definition == ["200"]
      assert answers.pipeline == ["200", "429"]
      assert answers.note =~ "429 is not in the definition: the pipeline's Respond step limit"
      assert row.drift?
    end

    test "a 4XX range covers the status", ctx do
      answering!(ctx, [respond("limit", %{"status" => "429"})])

      {row, answers} = answers(ctx, get_order(%{"4XX" => %{"description" => "client error"}}))

      assert answers.status == :same
      refute row.drift?
    end

    test "a wrapper's On error Respond counts, named in the note", ctx do
      wrapper =
        continue_pipeline!(ctx, "Errors", 10, %{
          on_error: [respond("unavailable", %{"status" => 503})]
        })

      answering!(ctx, [respond("ok", %{"status" => 200, "body" => ""})])

      {_row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.status == :pipeline_only

      assert answers.note =~
               "503 is not in the definition: pipeline #{wrapper.name}'s Respond step unavailable"
    end

    test "a templated status is computed, not compared", ctx do
      answering!(ctx, [respond("ok", %{"status" => 200})], %{
        on_error: [respond("error", %{"status" => "${error.status}"})]
      })

      {row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.status == :same
      assert "computed (${error.status})" in answers.pipeline
      assert answers.note =~ "The status of the pipeline's Respond step error is computed"
      refute row.drift?
    end

    test "a status only the definition lists is not drift", ctx do
      answering!(ctx, [respond("ok", %{"status" => 200})])

      {row, answers} =
        answers(
          ctx,
          get_order(%{"200" => %{"description" => "ok"}, "404" => %{"description" => "gone"}})
        )

      assert answers.status == :same
      assert answers.note =~ "No step answers 404"
      refute row.drift?
    end

    test "a covered Respond's body and content type are checked against the response", ctx do
      answering!(ctx, [
        respond("wrong-body", %{
          "status" => 200,
          "content_type" => "application/json",
          "body" => ~s({"name": "x"})
        }),
        respond("wrong-type", %{
          "status" => 200,
          "content_type" => "text/plain",
          "body" => "ok"
        }),
        respond("templated", %{
          "status" => 200,
          "content_type" => "application/json",
          "body" => ~s({"id": "${path.id}"})
        })
      ])

      {_row, answers} = answers(ctx, get_order(%{"200" => ok_response()}))

      assert answers.status == :differs
      assert answers.note =~ "Respond step wrong-body: the body does not match the schema"
      assert answers.note =~ "Respond step wrong-type: Content-Type text/plain"

      assert answers.note =~
               "Not checked, its body is computed: the pipeline's Respond step templated"
    end

    test "a Respond's body need not carry a required writeOnly property", ctx do
      answering!(ctx, [
        respond("no-secret", %{
          "status" => 200,
          "content_type" => "application/json",
          "body" => ~s({"id": "o1"})
        })
      ])

      schema = %{
        "type" => "object",
        "required" => ["id", "secret"],
        "properties" => %{
          "id" => %{"type" => "string"},
          "secret" => %{"type" => "string", "writeOnly" => true}
        }
      }

      response = %{
        "description" => "ok",
        "content" => %{"application/json" => %{"schema" => schema}}
      }

      {_row, answers} = answers(ctx, get_order(%{"200" => response}))

      assert answers.status == :same
    end

    test "a Fail's status counts, but not inside a try that catches it", ctx do
      fail = fn id, status ->
        %{"id" => id, "plugin" => "fail", "settings" => %{"type" => "gone", "status" => status}}
      end

      answering!(ctx, [
        %{
          "id" => "try-1",
          "type" => "try",
          "steps" => [fail.("caught", 410)],
          "catches" => [
            %{
              "errors" => [],
              "then" => "continue",
              "steps" => [respond("ok", %{"status" => 200})]
            }
          ]
        },
        fail.("missing", 404)
      ])

      {_row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.status == :pipeline_only
      assert answers.pipeline == ["200", "404"]
      assert answers.note =~ "404 is not in the definition: the pipeline's Fail step missing"
    end

    test "a Fail counts past a catch that does not keep it, but not when it goes on", ctx do
      fail = fn id, type, status ->
        %{"id" => id, "plugin" => "fail", "settings" => %{"type" => type, "status" => status}}
      end

      wrap = fn id, step, handler ->
        %{
          "id" => id,
          "type" => "try",
          "steps" => [step],
          "catches" => [Map.put(handler, "steps", [])]
        }
      end

      answering!(ctx, [
        wrap.("other-type", fail.("timeout-only", "gone", 410), %{
          "errors" => ["timeout"],
          "then" => "continue"
        }),
        wrap.("passes-on", fail.("propagated", "gone", 409), %{
          "errors" => ["*"],
          "then" => "propagate"
        }),
        Map.put(fail.("goes-on", "gone", 418), "on_error", "continue"),
        respond("ok", %{"status" => 200})
      ])

      {_row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.pipeline == ["200", "409", "410"]
    end

    test "an On error that answers with its own status keeps a Fail's from the client", ctx do
      fail = %{"id" => "missing", "plugin" => "fail", "settings" => %{"status" => 404}}

      answering!(ctx, [fail, respond("ok", %{"status" => 200})], %{
        on_error: [respond("error", %{"status" => 500})]
      })

      {_row, answers} =
        answers(
          ctx,
          get_order(%{"200" => %{"description" => "ok"}, "500" => %{"description" => "error"}})
        )

      assert answers.status == :same
      assert answers.pipeline == ["200", "500"]
    end

    test "a covered Respond's empty body, or a body against no content, differs", ctx do
      answering!(ctx, [
        respond("empty", %{
          "status" => 200,
          "content_type" => "application/json",
          "body" => ""
        }),
        respond("unexpected", %{"status" => 204, "content_type" => "text/plain", "body" => "x"})
      ])

      {_row, answers} =
        answers(
          ctx,
          get_order(%{"200" => ok_response(), "204" => %{"description" => "no content"}})
        )

      assert answers.status == :differs
      assert answers.note =~ "200 from the pipeline's Respond step empty sends no body"
      assert answers.note =~ "204 from the pipeline's Respond step unexpected sends a body"
    end

    test "a body of a media type that is not JSON is not read as JSON", ctx do
      answering!(ctx, [
        respond("text", %{"status" => 200, "content_type" => "text/plain", "body" => "hello"})
      ])

      text = %{
        "description" => "ok",
        "content" => %{"text/plain" => %{"schema" => %{"type" => "string"}}}
      }

      {_row, answers} = answers(ctx, get_order(%{"200" => text}))

      assert answers.status == :same
      refute answers.note
    end

    test "a Fail in After that the outer pipeline's try around its Continue keeps is left out",
         ctx do
      continue_pipeline!(ctx, "Catches", 10, %{
        implementation: [
          %{
            "id" => "try-continue",
            "type" => "try",
            "steps" => [%{"id" => "continue", "type" => "continue"}],
            "catches" => [
              %{
                "errors" => ["*"],
                "then" => "continue",
                "steps" => [respond("caught", %{"status" => 200})]
              }
            ]
          }
        ]
      })

      answering!(ctx, [respond("ok", %{"status" => 200})], %{
        after: [%{"id" => "late", "plugin" => "fail", "settings" => %{"status" => 418}}]
      })

      {_row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.status == :same
      assert answers.pipeline == ["200"]
    end

    test "another plugin's declared answers and error statuses count", ctx do
      answering!(ctx, [
        %{
          "id" => "limit",
          "plugin" => "rate_limit",
          "settings" => %{"requests" => 1, "per_seconds" => 1}
        },
        respond("ok", %{"status" => 200, "body" => ""})
      ])

      {_row, answers} = answers(ctx, get_order(%{"200" => %{"description" => "ok"}}))

      assert answers.status == :pipeline_only
      assert answers.pipeline == ["200", "429"]
      assert answers.note =~ "429 is not in the definition: the pipeline's rate_limit step limit"
    end

    test "a chain that only passes the upstream's answer on has no Answers fact", ctx do
      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])

      {_row, answers} = answers(ctx, get_order(%{"200" => ok_response()}))

      assert answers == nil
    end
  end

  describe "what the chain reads" do
    defp query(name), do: %{"type" => "query", "name" => name, "operator" => "exists"}

    defp header(name),
      do: %{"type" => "header", "name" => name, "operator" => "exists"}

    defp choice(id, conditions),
      do: %{
        "id" => id,
        "type" => "choice",
        "branches" => [%{"when" => conditions, "steps" => []}],
        "otherwise" => []
      }

    defp with_parameters(parameters),
      do: %{"/orders/{id}" => update_in(@get_order, ["get", "parameters"], &(&1 ++ parameters))}

    defp parameters(ctx, paths) do
      {:ok, report} = Drift.report(definition!(ctx, paths))
      row = row(report, "GET /orders/{id}")
      {row, fact(row, :parameters)}
    end

    test "a query parameter or header a step reads that the definition does not declare is drift",
         ctx do
      wrapper =
        continue_pipeline!(ctx, "Tenant", 10, %{
          before: [choice("choice-1", [header("X-Tenant")])]
        })

      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
        before: [
          choice("expand", [query("expand")]),
          %{
            "id" => "copy",
            "plugin" => "set",
            "settings" => %{
              "values" => [
                %{
                  "from" => %{"in" => "query", "name" => "page"},
                  "to" => %{"in" => "request_headers", "name" => "X-Page"}
                }
              ]
            }
          }
        ]
      })

      {row, parameters} =
        parameters(
          ctx,
          with_parameters([
            %{"name" => "page", "in" => "query"},
            %{"name" => "limit", "in" => "query"}
          ])
        )

      assert parameters.status == :pipeline_only
      assert parameters.pipeline == ["header X-Tenant", "query expand", "query page"]
      assert parameters.definition == ["query limit", "query page"]

      assert parameters.note =~
               "header X-Tenant is not in the definition: read by pipeline #{wrapper.name}'s step choice-1"

      assert parameters.note =~
               "query expand is not in the definition: read by the pipeline's step expand"

      assert parameters.note =~ "No step reads query limit"
      refute parameters.note =~ "X-Page"
      assert row.drift?
    end

    test "a Camel step's routes are Camel's text, not templates: only its inputs read headers" do
      camel = %{
        "id" => "select",
        "plugin" => "camel",
        "settings" => %{
          "host" => "erp",
          "route" => "main",
          "definition" => """
          - route:
              from:
                uri: direct:main
                steps:
                  - toD: "sql:select 1?dataSource=#erp_${header.company}"
          """,
          "inputs" => [%{"name" => "company", "value" => "${header.X-Company}", "as" => "header"}]
        }
      }

      pipeline = %{id: "p", name: "Get order", conditions: [], implementation: [camel]}

      assert {[%{in: "header", name: "X-Company", where: "step select"}], []} =
               Parameters.of_chain([pipeline])
    end

    test "declared parameters, an API key and standard headers are not drift", ctx do
      pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")], %{
        before: [
          choice("reads", [header("x-api-key"), header("Authorization"), query("page")])
        ]
      })

      paths = with_parameters([%{"name" => "page", "in" => "query"}])

      {:ok, report} =
        Drift.report(
          definition!(ctx, paths, %{
            document: %{
              "openapi" => "3.1.0",
              "info" => %{"title" => "Shop", "version" => "1"},
              "paths" => paths,
              "security" => [%{"key" => []}],
              "components" => %{
                "securitySchemes" => %{
                  "key" => %{"type" => "apiKey", "in" => "header", "name" => "X-API-Key"}
                }
              }
            }
          })
        )

      parameters = fact(row(report, "GET /orders/{id}"), :parameters)

      assert parameters.status == :same
      assert parameters.pipeline == ["header x-api-key", "query page"]
    end
  end
end
