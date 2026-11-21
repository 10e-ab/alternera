defmodule AlterneraProxy.Pipelines.ApiExamples.FromTrafficTest do
  @moduledoc """
  From traffic on a definition (`ApiExamples.FromTraffic`): one example
  per operation and status seen in the recorded traffic, from the best of
  each group's newest whole exchanges, under the tenant's masking.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples.FromTraffic
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  @paths %{
    "/orders" => %{
      "get" => %{
        "parameters" => [
          %{"name" => "status", "in" => "query", "schema" => %{"type" => "string"}}
        ],
        "responses" => %{
          "200" => %{
            "description" => "ok",
            "content" => %{
              "application/json" => %{
                "schema" => %{
                  "type" => "array",
                  "items" => %{
                    "type" => "object",
                    "required" => ["id"],
                    "properties" => %{"id" => %{"type" => "string"}}
                  }
                }
              }
            }
          },
          "404" => %{"description" => "none"}
        }
      }
    },
    "/orders/{id}" => %{
      "get" => %{
        "parameters" => [
          %{"name" => "id", "in" => "path", "required" => true, "schema" => %{"type" => "string"}}
        ],
        "responses" => %{"200" => %{"description" => "ok"}}
      }
    }
  }

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())
    tenant = TestHelpers.create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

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
        actor: actor,
        tenant: tenant.id
      )

    {:ok, tenant: tenant, actor: actor, definition: definition}
  end

  defp opts(ctx), do: [actor: ctx.actor, tenant: ctx.tenant.id]

  defp exchange(ctx, method, path, ago_s, attrs \\ %{}) do
    at = DateTime.add(DateTime.utc_now(), -ago_s, :second)

    create_http_exchange(
      ctx.tenant,
      Map.merge(
        %{method: method, url: "https://#{@host}/v1#{path}", requested_at: at, responded_at: at},
        attrs
      )
    )
  end

  defp json(body, status \\ 200),
    do: %{
      status_code: status,
      response_text_body: body,
      response_storage_type: :inline_text,
      response_body_size: byte_size(body)
    }

  defp plan(ctx, examples \\ []) do
    {:ok, plan} = FromTraffic.plan(ctx.definition, examples, opts(ctx))
    plan
  end

  defp examples(ctx) do
    {:ok, examples} = ApiExample.for_definition(ctx.definition.id, opts(ctx))
    Enum.sort_by(examples, &{&1.operation, &1.key})
  end

  test "one example per operation and status, from the exchange it came from", ctx do
    exchange(ctx, "GET", "/orders?status=open", 30, json(~s([{"id": "o1"}])))
    exchange(ctx, "GET", "/orders", 20, %{status_code: 404})
    exchange(ctx, "GET", "/orders/o7", 10, json(~s({"id": "o7"})))
    # Under no operation, outside the base path, and a HEAD of a GET.
    exchange(ctx, "GET", "/nothing", 5)
    create_http_exchange(ctx.tenant, %{url: "https://#{@host}/other", method: "GET"})
    exchange(ctx, "HEAD", "/orders", 3)

    plan = plan(ctx)

    assert Enum.map(plan.items, &{&1.operation, &1.key}) == [
             {"GET /orders", "traffic-200"},
             {"GET /orders", "traffic-404"},
             {"GET /orders/{id}", "traffic-200"}
           ]

    assert plan.requests == 6
    assert plan.unmatched == 3
    assert Enum.all?(plan.items, & &1.fits)

    {:ok, result} = FromTraffic.run(ctx.definition, plan.items, opts(ctx))
    assert result.failed == []
    assert length(result.created) == 3

    [orders, missing, one] = examples(ctx)
    assert orders.body["request"]["query"] == %{"status" => "open"}
    assert [%{"status" => "200", "value" => [%{"id" => "o1"}]}] = orders.body["responses"]
    assert [%{"status" => "404"}] = missing.body["responses"]
    assert one.body["request"]["path"] == %{"id" => "o7"}
  end

  test "a fitting exchange wins over a newer one that does not fit", ctx do
    fits = exchange(ctx, "GET", "/orders", 30, json(~s([{"id": "o1"}])))
    exchange(ctx, "GET", "/orders", 10, json(~s([{"id": 1}])))

    assert [%{exchange_id: id, fits: true}] = plan(ctx).items
    assert id == fits.id
  end

  test "with none that fits, the newest is taken and says so", ctx do
    exchange(ctx, "GET", "/orders", 30, json(~s([{"id": 1}])))
    newest = exchange(ctx, "GET", "/orders", 10, json(~s([{"id": 2}])))

    assert [%{exchange_id: id, fits: false}] = plan(ctx).items
    assert id == newest.id
  end

  test "an exchange that leaves nothing out wins over a newer one that does", ctx do
    whole = exchange(ctx, "GET", "/orders", 30, json(~s([{"id": "o1"}])))

    exchange(
      ctx,
      "GET",
      "/orders",
      10,
      Map.put(json(~s([{"id": "o2"}])), :request_headers, %{"authorization" => "Bearer secret"})
    )

    assert [%{exchange_id: id, left_out: []}] = plan(ctx).items
    assert id == whole.id
  end

  test "credentials are never taken, and the plan lists them", ctx do
    exchange(
      ctx,
      "GET",
      "/orders",
      10,
      Map.put(json(~s([{"id": "o2"}])), :request_headers, %{"authorization" => "Bearer secret"})
    )

    assert [%{left_out: ["header authorization (never taken)"]} = item] = plan(ctx).items
    {:ok, %{created: [example]}} = FromTraffic.run(ctx.definition, [item], opts(ctx))
    refute example.source =~ "secret"
  end

  test "a status whose exchanges were all cut is named, not made", ctx do
    exchange(
      ctx,
      "GET",
      "/orders",
      10,
      Map.put(json(~s([{"id": "o1"}])), :response_is_truncated, true)
    )

    plan = plan(ctx)
    assert plan.items == []

    assert plan.unmade == [
             %{group: "GET /orders traffic-200", reason: "no exchange recorded whole"}
           ]
  end

  test "a key an operation has is left alone; one taken since the plan is skipped", ctx do
    exchange(ctx, "GET", "/orders", 30, json(~s([{"id": "o1"}])))
    exchange(ctx, "GET", "/orders", 20, %{status_code: 404})

    {:ok, mine} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: ctx.definition.id,
          operation: "GET /orders",
          key: "traffic-200",
          source: "responses:\n  - status: '200'\n"
        },
        opts(ctx)
      )

    plan = plan(ctx, [mine])
    assert Enum.map(plan.items, & &1.key) == ["traffic-404"]
    assert plan.have == 1

    # Taken between the plan and the run.
    {:ok, _since} =
      ApiExample.create(
        %{
          tenant_id: ctx.tenant.id,
          api_definition_id: ctx.definition.id,
          operation: "GET /orders",
          key: "traffic-404",
          source: "responses:\n  - status: '404'\n"
        },
        opts(ctx)
      )

    assert {:ok, %{created: [], skipped: ["GET /orders traffic-404"]}} =
             FromTraffic.run(ctx.definition, plan.items, opts(ctx))
  end

  test "a status the definition does not list is named with the reason", ctx do
    exchange(ctx, "GET", "/orders", 10, %{status_code: 500})

    plan = plan(ctx)
    assert plan.items == []

    assert plan.unmade == [
             %{group: "GET /orders traffic-500", reason: "the definition has no response 500"}
           ]
  end

  test "a body of a type the response does not list is left out, not refused", ctx do
    exchange(ctx, "GET", "/orders/o7", 10, json(~s({"id": "o7"})))

    assert [%{key: "traffic-200", left_out: [left]} = item] = plan(ctx).items
    assert left =~ "response 200 has no content as application/json"

    assert {:ok, %{created: [_example], failed: []}} =
             FromTraffic.run(ctx.definition, [item], opts(ctx))
  end
end
