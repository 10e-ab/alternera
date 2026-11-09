defmodule AlterneraProxy.Mcp.PipelinesToolsWayOutTest do
  @moduledoc """
  What the MCP tools say about a request the pipelines around it answer
  otherwise: an endpoint whose Script copies a named value the script does
  not set leaves its wrapper's required inner parameter unfilled, so the
  wrapper's Continue fails on the way out. `preview_pipeline` reports the
  client's answer in `final` (from the way out, with the error), not the
  endpoint's own 200 in `response.after`; `validate_pipeline` warns about
  the Copy row.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.TestHelpers

  @continue %{"id" => "next", "plugin" => "continue"}

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, tenant: tenant, actor: actor, host: "way-out-#{tenant.id}.example.com"}
  end

  defp run(action, args, ctx) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  # The fields as plain JSON, the form the tool's caller reads.
  defp json(result), do: result |> Jason.encode!() |> Jason.decode!()

  defp implementation(copied),
    do: [
      %{
        "id" => "fill",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => "outputs.health = {ok = true}\noutputs.api_name = 'api'\nreturn nil",
          "targets" => [
            %{
              "output" => "outputs",
              "key" => copied,
              "to" => %{"in" => "outer", "name" => "health"}
            },
            %{
              "output" => "outputs",
              "key" => "api_name",
              "to" => %{"in" => "outer", "name" => "api_name"}
            }
          ]
        }
      },
      %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
    ]

  defp onion(ctx, copied) do
    {:ok, wrapper} =
      run(
        :create_pipeline,
        %{
          name: "platform · health",
          host_pattern: ctx.host,
          priority: 50,
          parameters: [
            %{"name" => "health", "kind" => "inner", "type" => "json", "required" => true},
            %{"name" => "api_name", "kind" => "inner", "required" => true}
          ],
          implementation: [@continue]
        },
        ctx
      )

    {:ok, endpoint} =
      run(
        :create_pipeline,
        %{
          name: "api · health",
          host_pattern: ctx.host,
          priority: 100,
          implementation: implementation(copied)
        },
        ctx
      )

    wrapper_id = json(wrapper)["id"]
    endpoint_id = json(endpoint)["id"]

    exchange =
      AlterneraProxy.ListFixtures.create_http_exchange(ctx.tenant, %{
        url: "https://#{ctx.host}/health",
        direction: :reverse,
        status_code: 200,
        applied_pipeline_ids: [wrapper_id, endpoint_id]
      })

    # What the exchange recorded of each pipeline: the preview runs the ones
    # placed before the endpoint on its way out.
    for id <- [wrapper_id, endpoint_id] do
      AlterneraProxy.PipelineFactory.insert_pipeline_execution(%{
        tenant_id: ctx.tenant.id,
        pipeline_id: id,
        exchange_id: exchange.id,
        original_url: "https://#{ctx.host}/health"
      })
    end

    {endpoint_id, exchange}
  end

  test "preview_pipeline reports the way out's answer in final, not the endpoint's 200", ctx do
    {endpoint_id, exchange} = onion(ctx, "healthh")

    {:ok, result} =
      run(:preview_pipeline, %{pipeline_id: endpoint_id, exchange_id: exchange.id}, ctx)

    result = json(result)

    # The endpoint's own answer is still 200: that is not what the client gets.
    assert result["response"]["after"]["status"] == 200

    assert %{"from" => "way_out", "status" => status, "error" => error} = result["final"]
    assert status != 200
    assert error["type"] == "input_error"
    assert error["message"] =~ "health is an inner parameter of platform · health"
    assert error["pipeline_name"] == "platform · health"
  end

  test "preview_pipeline's final is the endpoint's answer when the way out lets it through",
       ctx do
    {endpoint_id, exchange} = onion(ctx, "health")

    {:ok, result} =
      run(:preview_pipeline, %{pipeline_id: endpoint_id, exchange_id: exchange.id}, ctx)

    assert %{"from" => "way_out", "status" => 200, "error" => nil} = json(result)["final"]
  end

  test "validate_pipeline warns about a Copy row's name the script does not set", ctx do
    {:ok, result} =
      run(
        :validate_pipeline,
        %{
          name: "api · health",
          host_pattern: ctx.host,
          implementation: implementation("healthh")
        },
        ctx
      )

    assert "implementation step fill: copies output healthh, which the script neither declares nor assigns" in json(
             result
           )["warnings"]
  end
end
