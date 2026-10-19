defmodule ReactiveProxy.Mcp.PipelinesToolsWrapperParametersTest do
  @moduledoc """
  The MCP tools and a wrapper's wrapper parameters (spec 059 FR-040,
  FR-044, Q10): `create_pipeline` takes them in `parameters` with kind
  `wrapper` (there is no `expects` argument any more); `get_pipeline`
  returns them and, for a wrapper, its endpoints classed matches or may
  match with the wrapper parameters each fills, for an inner pipeline the
  wrappers around it with their wrapper parameters; `match_test_pipelines`
  says, for a sample request, which matched wrapper has which wrapper
  parameter and whether the endpoint that answers fills it;
  `validate_pipeline` returns the refusals keyed by section and node.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.PipelinesTools
  alias ReactiveProxy.TestHelpers

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [%{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}]

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp path(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method(value), do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp fill(name),
    do: %{
      "id" => "fill-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "wrapper", "name" => name}}]
      }
    }

  @read_health %{
    "id" => "health-status",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" => "return json.encode(input.health)",
      "targets" => [
        %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "X-Health"}}
      ]
    }
  }

  defp onion(ctx) do
    {:ok, wrapper} =
      run(
        :create_pipeline,
        %{
          name: "platform · health",
          host_pattern: @host,
          priority: 50,
          conditions: [path("regex", "/health$"), method("GET")],
          parameters: @health,
          implementation: [@continue],
          after: [@read_health]
        },
        ctx
      )

    endpoint = fn name, path, before ->
      {:ok, created} =
        run(
          :create_pipeline,
          %{
            name: name,
            host_pattern: @host,
            priority: 100,
            conditions: [method("GET"), path("equals", path)],
            before: before,
            implementation: [
              %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
            ]
          },
          ctx
        )

      created
    end

    orders = endpoint.("orders-api · GET /health", "/orders-api/v1/health", [fill("health")])
    stock = endpoint.("stock-api · GET /health", "/stock-api/v1/health", [])

    %{wrapper: wrapper, orders: orders, stock: stock}
  end

  test "create_pipeline stores wrapper parameters; the endpoint that does not fill one gets a warning",
       ctx do
    %{wrapper: wrapper, stock: stock} = onion(ctx)

    assert [%{"name" => "health", "required" => true, "type" => "json", "kind" => "wrapper"}] =
             wrapper.parameters

    assert Enum.any?(
             stock.warnings,
             &(&1 =~ "has a required wrapper parameter health" and &1 =~ wrapper.id)
           )
  end

  test "create_pipeline takes no expects argument any more", ctx do
    assert {:error, _} =
             run(
               :create_pipeline,
               %{
                 name: "old · health",
                 host_pattern: @host,
                 expects: @health,
                 implementation: [@continue]
               },
               ctx
             )
  end

  test "get_pipeline on a wrapper lists its endpoints, classed, with what each fills", ctx do
    %{wrapper: wrapper, orders: orders, stock: stock} = onion(ctx)

    {:ok, got} = run(:get_pipeline, %{pipeline_id: wrapper.id}, ctx)

    assert got.parameters == wrapper.parameters

    assert Enum.sort_by(got.inner, & &1.name) == [
             %{id: orders.id, name: orders.name, class: "matches", fills: ["health"]},
             %{id: stock.id, name: stock.name, class: "matches", fills: []}
           ]
  end

  test "get_pipeline on an endpoint lists the wrappers around it with their wrapper parameters",
       ctx do
    %{wrapper: wrapper, orders: orders} = onion(ctx)

    {:ok, got} = run(:get_pipeline, %{pipeline_id: orders.id}, ctx)

    assert [%{id: id, name: "platform · health", class: "matches", parameters: parameters}] =
             got.wrappers

    assert id == wrapper.id
    assert [%{"name" => "health", "kind" => "wrapper"}] = parameters
  end

  test "match_test_pipelines says which wrapper has which wrapper parameter and whether the endpoint fills it",
       ctx do
    %{wrapper: wrapper, orders: orders, stock: stock} = onion(ctx)

    for {endpoint, path, fills?} <- [
          {orders, "/orders-api/v1/health", true},
          {stock, "/stock-api/v1/health", false}
        ] do
      {:ok, result} =
        run(:match_test_pipelines, %{method: "GET", url: "http://#{@host}#{path}"}, ctx)

      assert [parameter] = result.wrapper_parameters

      refute Map.has_key?(result, :expectations)
      assert parameter.wrapper_id == wrapper.id
      assert parameter.name == "health"
      assert parameter.required == true
      assert parameter.endpoint_id == endpoint.id
      assert parameter.fills == fills?
    end
  end

  test "validate_pipeline refuses a write no wrapper declares, keyed by node", ctx do
    onion(ctx)

    {:ok, result} =
      run(
        :validate_pipeline,
        %{
          name: "other · GET /health",
          host_pattern: @host,
          priority: 100,
          conditions: [method("GET"), path("equals", "/other/v1/health")],
          before: [fill("helth")],
          implementation: [
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
          ]
        },
        ctx
      )

    refute result.valid
    assert [%{section: "before", node: "fill-helth", message: message}] = result.errors
    assert message =~ "no pipeline that may wrap this one has a wrapper parameter helth"
  end

  test "the removed expects argument is refused, naming the replacement", ctx do
    for action <- [:create_pipeline, :validate_pipeline] do
      assert {:error, error} =
               run(
                 action,
                 %{name: "w", host_pattern: "w.example.com", expects: @health},
                 ctx
               )

      message = Exception.message(error)
      assert message =~ "expects was removed", inspect(action)
      assert message =~ ~s|"kind": "wrapper"|
    end
  end
end
