defmodule AlterneraProxy.Integration.ValidateApiConfiguredSkipH1Test do
  @moduledoc """
  A Validate API definition step in After at the HTTP/1.1 reverse door.
  The upstream's answer is one the definition does not give (its body is
  not JSON), so the step fails it with 502; a wrapper pipeline whose
  Configuration step sets `response_check: skip` lets it through
  untouched, without holding the response body for the step
  (`Runner.skip_configured/1`). `request_check: skip` does the same for a
  step in Before, which otherwise fails a path the definition does not
  have, answering the 404 or 405 its error carries (declared in its
  `raises/1`), never the 502 of an undeclared one, and runs before an
  inner pipeline's own answer.
  """

  # async: false — shared-mode sandbox so listener/recorder processes can reach
  # Repo + TrafficRepo.
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration
  @moduletag :reverse_proxy
  @moduletag :use_traffic_repo
  @moduletag timeout: 120_000

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.ReverseProxyTestHelpers
  import AlterneraProxy.TestHelpers, only: [assert_eventually: 1]

  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.TrafficRepo

  @paths %{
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
  }

  setup do
    listeners = start_reverse_listeners!()
    tenant = create_reverse_tenant!()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    host = unique_hostname("validate-skip")
    upstream = start_upstream!(body: "upstream-ok")
    create_reverse_site!(tenant, hostname: host, upstream_port: upstream.port)

    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Orders",
          namespace: "orders",
          hosts: [host],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Orders", "version" => "1"},
            "paths" => @paths
          }
        },
        actor: user,
        tenant: tenant.id
      )

    %{http_port: listeners.http_port, tenant: tenant, host: host}
  end

  defp add(ctx, name, priority, flow) do
    insert_pipeline(%{
      tenant_id: ctx.tenant.id,
      name: name,
      host_pattern: ctx.host,
      enabled: true,
      priority: priority,
      conditions: [],
      flow: flow
    })

    Pipelines.Engine.clear_cache(ctx.tenant.id)
  end

  defp orders_api(ctx) do
    add(ctx, "Orders", 100, [
      %{"id" => "upstream", "type" => "upstream"},
      %{
        "id" => "check-response",
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Orders"}
      }
    ])
  end

  defp production(ctx, value, key \\ "response_check") do
    add(ctx, "Production", 10, [
      %{
        "id" => "settings",
        "plugin" => "configuration",
        "settings" => %{"plugins" => %{"validate_api" => %{key => value}}}
      },
      %{"id" => "next", "type" => "continue"}
    ])
  end

  # assert_eventually retries only on a raised assertion, so the wait
  # asserts rather than returning a boolean.
  defp await_body_facts(ctx) do
    assert_eventually(fn ->
      assert facts = body_facts(ctx)
      facts
    end)
  end

  defp body_facts(ctx) do
    sql =
      "SELECT metadata::text FROM http_exchanges WHERE tenant_id = $1 AND url LIKE '%/orders'"

    case TrafficRepo.query(sql, [Ecto.UUID.dump!(ctx.tenant.id)]) do
      {:ok, %{rows: [[metadata] | _]}} -> metadata
      _none -> nil
    end
  end

  test "without a Configuration step the step holds the body and fails the answer", ctx do
    orders_api(ctx)

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/orders", [{"Host", ctx.host}])
    assert response.status == 502

    # What the skip below leaves out.
    facts = await_body_facts(ctx)
    assert facts =~ "response_held"
  end

  test "a Configuration step's skip lets the answer through, its body not held", ctx do
    orders_api(ctx)
    production(ctx, "skip")

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/orders", [{"Host", ctx.host}])
    assert response.status == 200
    assert response.body == "upstream-ok"

    facts = await_body_facts(ctx)
    refute facts =~ "response_held"
  end

  test "a Configuration step's run keeps the check", ctx do
    orders_api(ctx)
    production(ctx, "run")

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/orders", [{"Host", ctx.host}])
    assert response.status == 502
  end

  defp orders_requests(ctx) do
    add(ctx, "Orders requests", 100, [
      %{
        "id" => "check-request",
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Orders"}
      },
      %{"id" => "upstream", "type" => "upstream"}
    ])
  end

  test "a Configuration step's request_check skip lets a request the definition lacks through",
       ctx do
    orders_requests(ctx)

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/missing", [{"Host", ctx.host}])
    # Failed by the check, with the status its error carries.
    assert response.status == 404
    assert response.body =~ ~s("code":"validation")

    production(ctx, "skip", "request_check")

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/missing", [{"Host", ctx.host}])
    assert response.status == 200
    assert response.body == "upstream-ok"
  end

  test "an uncaught request mismatch answers the status the check declares", ctx do
    orders_requests(ctx)

    # A path the definition has, with a method it does not.
    assert {:ok, response} = h1_request(ctx.http_port, "DELETE", "/orders", [{"Host", ctx.host}])
    assert response.status == 405
    assert response.body =~ ~s("code":"validation")
  end

  test "an inner pipeline's own answer waits for an outer request check", ctx do
    add(ctx, "Checks", 10, [
      %{
        "id" => "check-request",
        "plugin" => "validate_api",
        "settings" => %{"api_definition" => "Orders"}
      },
      %{"id" => "next", "type" => "continue"}
    ])

    add(ctx, "Answers", 100, [
      %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
      }
    ])

    # A GET with no body: the check runs in the request body phase all
    # the same, before the inner answer goes out.
    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/missing", [{"Host", ctx.host}])
    assert response.status == 404

    assert {:ok, response} = h1_request(ctx.http_port, "GET", "/orders", [{"Host", ctx.host}])
    assert response.status == 200
    assert response.body == "answered"
  end
end
