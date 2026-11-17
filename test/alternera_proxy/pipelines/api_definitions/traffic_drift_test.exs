defmodule AlterneraProxy.Pipelines.ApiDefinitions.TrafficDriftTest do
  @moduledoc """
  The drift report's traffic check: the recorded requests to a
  definition's hosts of the last days, each matched to an operation, the
  statuses it does not list, the bodies its schemas refuse, the query
  names it does not declare and the requests no operation matches.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.Infer
  alias AlterneraProxy.Pipelines.ApiDefinitions.Traffic
  alias AlterneraProxy.Pipelines.ApiDefinitions.TrafficDrift
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  @paths %{
    "/orders/{id}" => %{
      "get" => %{
        "parameters" => [
          %{"name" => "expand", "in" => "query", "schema" => %{"type" => "string"}}
        ],
        "responses" => %{
          "200" => %{
            "description" => "ok",
            "content" => %{
              "application/json" => %{
                "schema" => %{
                  "type" => "object",
                  "required" => ["id"],
                  "properties" => %{"id" => %{"type" => "integer"}}
                }
              }
            }
          },
          "4XX" => %{"description" => "refused"}
        }
      }
    },
    "/orders" => %{
      "post" => %{
        "requestBody" => %{
          "content" => %{
            "application/json" => %{
              "schema" => %{
                "type" => "object",
                "required" => ["sku"],
                "properties" => %{"sku" => %{"type" => "string"}}
              }
            }
          }
        },
        "responses" => %{"201" => %{"description" => "created"}}
      }
    },
    "/ping" => %{"get" => %{"responses" => %{"204" => %{"description" => "up"}}}}
  }

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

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

  defp exchange(ctx, method, url, attrs \\ %{}) do
    create_http_exchange(ctx.tenant, Map.merge(%{method: method, url: url}, attrs))
  end

  defp json(body), do: %{response_text_body: body, response_storage_type: :inline_text}

  test "reports statuses, refused bodies, query names and unmatched requests", ctx do
    base = "https://#{@host}/v1"

    exchange(
      ctx,
      "GET",
      base <> "/orders/1?expand=x&debug=1",
      Map.merge(json(~s({"id": 1})), %{query_params: %{"expand" => "x", "debug" => "1"}})
    )

    failing = exchange(ctx, "GET", base <> "/orders/2", %{status_code: 500})
    refused = exchange(ctx, "GET", base <> "/orders/3", json(~s({"id": "three"})))
    exchange(ctx, "GET", base <> "/orders/4", json(~s({"id": "masked:0123abcd"})))
    exchange(ctx, "GET", base <> "/orders/5", %{status_code: 404})

    exchange(ctx, "POST", base <> "/orders", %{
      status_code: 201,
      request_text_body: ~s({"sku": 1}),
      request_storage_type: :inline_text,
      request_content_type: "application/json"
    })

    exchange(ctx, "POST", base <> "/orders", %{
      status_code: 201,
      request_text_body: ~s({"sku"),
      request_storage_type: :inline_text,
      request_content_type: "application/json",
      request_is_truncated: true
    })

    exchange(ctx, "GET", base <> "/carts/1")
    exchange(ctx, "GET", base <> "/carts/2")
    exchange(ctx, "GET", "https://#{@host}/health")
    # No OpenAPI operation has these methods: not read.
    exchange(ctx, "CONNECT", "https://#{@host}:443")
    exchange(ctx, "PURGE", base <> "/orders/1")
    # Another host, and one too old: not read.
    exchange(ctx, "GET", "https://other.example.com/v1/orders/1")

    exchange(ctx, "GET", base <> "/orders/9", %{
      requested_at: DateTime.add(DateTime.utc_now(), -8 * 86_400, :second)
    })

    assert {:ok, report} = TrafficDrift.report(ctx.definition, ctx.user)

    assert report.read == 10
    assert report.outside_base == 1
    assert report.window_days == Traffic.window_days()

    get = Enum.find(report.operations, &(&1.key == "GET /orders/{id}"))
    assert get.requests == 5
    assert get.statuses == [{500, 1}]
    assert get.query_names == ["debug"]
    assert %{checked: 3, failed: 1, skipped: 0} = get.response_body
    assert get.response_body.first_error == "$.id: type must be integer"
    refute get.response_body.first_error =~ "three"

    # The exchanges behind each finding, for the tab's links and the
    # assistant: the refused body with its own errors, the unlisted status.
    assert [%{id: refused_id, error: "$.id: type must be integer", at: %DateTime{}}] =
             get.response_body.refused

    assert refused_id == to_string(refused.id)
    assert [%{id: failing_id}] = get.status_examples[500]
    assert failing_id == to_string(failing.id)
    assert get.drift?

    post = Enum.find(report.operations, &(&1.key == "POST /orders"))
    assert %{checked: 1, failed: 1, skipped: 1} = post.request_body
    assert post.request_body.first_error =~ "$.sku"

    assert report.unmatched == [
             %{method: "GET", path: "/carts/{cartId}", requests: 2, pipeline: nil}
           ]

    assert report.without_traffic == ["GET /ping"]
  end

  test "a definition with no hosts reads nothing", ctx do
    {:ok, library} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Library",
          namespace: "library",
          document: %{"openapi" => "3.1.0", "info" => %{"title" => "L", "version" => "1"}}
        },
        actor: ctx.user,
        tenant: ctx.tenant.id
      )

    exchange(ctx, "GET", "https://#{@host}/v1/orders/1")

    assert {:ok, %{read: 0, operations: [], unmatched: []}} =
             TrafficDrift.report(library, ctx.user)
  end

  test ":since and :until read the window they name", ctx do
    now = DateTime.utc_now()
    ago = &DateTime.add(now, -&1 * 86_400, :second)
    base = "https://#{@host}/v1"

    exchange(ctx, "GET", base <> "/orders/1", %{requested_at: ago.(1)})
    exchange(ctx, "GET", base <> "/orders/2", %{requested_at: ago.(3)})
    exchange(ctx, "GET", base <> "/orders/3", %{requested_at: ago.(6)})

    assert {:ok, %{read: 1}} =
             TrafficDrift.report(ctx.definition, ctx.user, since: ago.(4), until: ago.(2))

    assert {:ok, %{read: 2}} = TrafficDrift.report(ctx.definition, ctx.user, since: ago.(4))
  end

  test "another tenant's traffic is not read", ctx do
    other = TestHelpers.create_tenant()
    create_http_exchange(other, %{url: "https://#{@host}/v1/orders/1"})

    assert {:ok, %{read: 0}} = TrafficDrift.report(ctx.definition, ctx.user)
  end

  test "a wildcard host reads the hosts under it, not the bare domain", ctx do
    exchange(ctx, "GET", "https://eu.example.com/v1/orders/1")
    exchange(ctx, "GET", "https://example.com/v1/orders/1")
    exchange(ctx, "GET", "https://user@us.example.com:8443/v1/orders/1")

    assert {:ok, samples} = Traffic.samples(ctx.tenant.id, ["*.example.com"], ctx.user)
    assert length(samples) == 2
  end

  test "a body over the tenant's inspection limit is skipped as cut, not read", ctx do
    exchange(
      ctx,
      "GET",
      "https://#{@host}/v1/carts/7",
      Map.merge(json(~s({"items": []})), %{response_body_size: 2_000_000})
    )

    exchange(ctx, "GET", "https://#{@host}/v1/carts/8", json(~s({"items": []})))

    {:ok, samples} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)
    assert samples |> Enum.map(& &1.response) |> Enum.sort() == [:cut, {:json, %{"items" => []}}]
  end

  test "a request body over the limit is skipped too", ctx do
    exchange(ctx, "POST", "https://#{@host}/v1/carts", %{
      request_text_body: ~s({"id": 1}),
      request_storage_type: :inline_text,
      request_body_size: 2_000_000
    })

    {:ok, [sample]} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)
    assert sample.request == :cut
  end

  test "a stored file is measured, not trusted to its recorded size", ctx do
    dir = Path.join(AlterneraProxy.BodyStorage.storage_root(), "traffic-test")
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{System.unique_integer([:positive])}.json")
    File.write!(path, ~s({"pad": "#{String.duplicate("x", 2_100_000)}"}))
    on_exit(fn -> File.rm(path) end)

    exchange(ctx, "GET", "https://#{@host}/v1/carts/7", %{
      response_storage_type: :file,
      response_body_file_path: path,
      response_body_size: 0
    })

    {:ok, [sample]} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)
    assert sample.response == :cut
  end

  test "an inline body over the limit is skipped when its recorded size is 0", ctx do
    big = ~s({"pad": "#{String.duplicate("x", 1_100_000)}"})

    exchange(
      ctx,
      "GET",
      "https://#{@host}/v1/carts/7",
      Map.put(json(big), :response_body_size, 0)
    )

    {:ok, [sample]} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)
    assert sample.response == :cut
  end

  test "one check decodes at most its total of body bytes", ctx do
    for id <- 7..9,
        do: exchange(ctx, "GET", "https://#{@host}/v1/carts/#{id}", json(~s({"items": []})))

    {:ok, samples} = Traffic.samples(ctx.tenant.id, [@host], ctx.user, total_body_bytes: 30)
    responses = Enum.map(samples, & &1.response)
    assert Enum.count(responses, &(&1 == :cut)) == 1
    assert Enum.count(responses, &match?({:json, _}, &1)) == 2
  end

  test "what a Serve API definition step answered is not traffic", ctx do
    pipeline_id = Ecto.UUID.generate()
    answered = %{answered_by: "pipeline", applied_pipeline_ids: [pipeline_id]}

    steps = [
      %{"id" => "serve", "plugin" => "serve_api", "outcome" => "responded"},
      %{"id" => "mock", "plugin" => "respond", "outcome" => "responded"}
    ]

    served =
      exchange(ctx, "GET", "https://#{@host}/v1/openapi.json", Map.merge(json("{}"), answered))

    # The same pipeline answering with another step, or letting the
    # upstream answer, is traffic.
    mocked = exchange(ctx, "GET", "https://#{@host}/v1/carts/8", Map.merge(json("{}"), answered))
    exchange(ctx, "GET", "https://#{@host}/v1/carts/7", %{applied_pipeline_ids: [pipeline_id]})

    for {exchange, step_id} <- [{served, "serve"}, {mocked, "mock"}] do
      PipelineFactory.insert_pipeline_execution(%{
        tenant_id: ctx.tenant.id,
        pipeline_id: pipeline_id,
        exchange_id: exchange.id,
        summary: %{
          "steps" => steps,
          "answered_by" => %{"pipeline_id" => pipeline_id, "step_id" => step_id}
        }
      })
    end

    {:ok, samples} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)
    assert samples |> Enum.map(& &1.path) |> Enum.sort() == ["/v1/carts/7", "/v1/carts/8"]
  end

  test "the samples infer a document", ctx do
    exchange(ctx, "GET", "https://#{@host}/v1/carts/7", json(~s({"items": []})))
    {:ok, samples} = Traffic.samples(ctx.tenant.id, [@host], ctx.user)

    {document, summary} = Infer.document("Shop", samples, "/v1")
    assert summary.operations == 1
    assert Map.has_key?(document["paths"], "/carts/{cartId}")
  end
end
