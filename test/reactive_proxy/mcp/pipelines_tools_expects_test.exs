defmodule ReactiveProxy.Mcp.PipelinesToolsExpectsTest do
  @moduledoc """
  The MCP tools and a wrapper's expected values (spec 059 FR-040,
  FR-044): `create_pipeline` and `update_pipeline` take `expects`;
  `get_pipeline` returns them and, for a wrapper, its endpoints classed
  matches or may match with what each provides, for an inner pipeline the
  wrappers around it and what they expect; `match_test_pipelines` says,
  for a sample request, which matched wrapper expects which value and
  whether the endpoint that answers provides it; `validate_pipeline`
  returns the refusals keyed by section and node.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.PipelinesTools
  alias ReactiveProxy.TestHelpers

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [%{"name" => "health", "required" => true, "type" => "json"}]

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

  defp provide(name),
    do: %{
      "id" => "provide-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => name}}]
      }
    }

  @read_health %{
    "id" => "health-status",
    "plugin" => "script",
    "settings" => %{
      "language" => "lua",
      "source" => "return json.encode(provided.health)",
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
          expects: @health,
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

    orders = endpoint.("orders-api · GET /health", "/orders-api/v1/health", [provide("health")])
    stock = endpoint.("stock-api · GET /health", "/stock-api/v1/health", [])

    %{wrapper: wrapper, orders: orders, stock: stock}
  end

  test "create_pipeline stores expects; the endpoint that forgets it gets a warning", ctx do
    %{wrapper: wrapper, stock: stock} = onion(ctx)

    assert [%{"name" => "health", "required" => true, "type" => "json"}] = wrapper.expects
    assert Enum.any?(stock.warnings, &(&1 =~ "expects health" and &1 =~ wrapper.id))
  end

  test "get_pipeline on a wrapper lists its endpoints, classed, with what each provides", ctx do
    %{wrapper: wrapper, orders: orders, stock: stock} = onion(ctx)

    {:ok, got} = run(:get_pipeline, %{pipeline_id: wrapper.id}, ctx)

    assert got.expects == wrapper.expects

    assert Enum.sort_by(got.inner, & &1.name) == [
             %{id: orders.id, name: orders.name, class: "matches", provides: ["health"]},
             %{id: stock.id, name: stock.name, class: "matches", provides: []}
           ]
  end

  test "get_pipeline on an endpoint lists the wrappers around it and what they expect", ctx do
    %{wrapper: wrapper, orders: orders} = onion(ctx)

    {:ok, got} = run(:get_pipeline, %{pipeline_id: orders.id}, ctx)

    assert [%{id: id, name: "platform · health", class: "matches", expects: expects}] =
             got.wrappers

    assert id == wrapper.id
    assert [%{"name" => "health"}] = expects
  end

  test "match_test_pipelines says which wrapper expects what and whether the endpoint provides it",
       ctx do
    %{wrapper: wrapper, orders: orders, stock: stock} = onion(ctx)

    for {endpoint, path, provides?} <- [
          {orders, "/orders-api/v1/health", true},
          {stock, "/stock-api/v1/health", false}
        ] do
      {:ok, result} =
        run(:match_test_pipelines, %{method: "GET", url: "http://#{@host}#{path}"}, ctx)

      assert [expectation] = result.expectations

      assert expectation.wrapper_id == wrapper.id
      assert expectation.name == "health"
      assert expectation.required == true
      assert expectation.endpoint_id == endpoint.id
      assert expectation.provides == provides?
    end
  end

  test "validate_pipeline refuses a write no wrapper expects, keyed by node", ctx do
    onion(ctx)

    {:ok, result} =
      run(
        :validate_pipeline,
        %{
          name: "other · GET /health",
          host_pattern: @host,
          priority: 100,
          conditions: [method("GET"), path("equals", "/other/v1/health")],
          before: [provide("helth")],
          implementation: [
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
          ]
        },
        ctx
      )

    refute result.valid
    assert [%{section: "before", node: "provide-helth"}] = result.errors
  end
end
