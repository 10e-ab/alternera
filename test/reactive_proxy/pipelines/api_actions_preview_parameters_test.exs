defmodule ReactiveProxy.Pipelines.ApiActionsPreviewParametersTest do
  @moduledoc """
  `ApiActions.preview/2` (the MCP tool `preview_pipeline`, the JSON:API
  preview route) with the values a preview stands in for (spec 059
  FR-044): `inputs`, the parameters of a pipeline another calls, bound as
  a call binds them (a missing required one is `input_error`), and
  `provided`, the values a wrapper expects from the pipelines inside it,
  put in at its Continue.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Pipelines.ApiActions
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://preview.example.test/svc/v1/health",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, exchange: exchange, context: %{actor: actor, tenant: tenant.id}}
  end

  defp callee(exchange),
    do: %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      parameters: [
        %{"name" => "name", "required" => true},
        %{"name" => "lang", "default" => "en"}
      ],
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "Hello ${input.name} ${input.lang}"}
        }
      ]
    }

  test "inputs: the parameters are bound as a call binds them", %{
    exchange: exchange,
    context: context
  } do
    assert {:ok, result} =
             ApiActions.preview(Map.put(callee(exchange), :inputs, %{"name" => "ada"}), context)

    assert Jason.encode!(result) =~ "Hello ada en"
  end

  test "inputs: a missing required parameter is input_error", %{
    exchange: exchange,
    context: context
  } do
    assert {:ok, result} = ApiActions.preview(Map.put(callee(exchange), :inputs, %{}), context)

    json = Jason.encode!(result)
    assert json =~ "input_error"
    assert json =~ "name is required"
  end

  test "provided: a wrapper's After reads the values given", %{
    exchange: exchange,
    context: context
  } do
    args = %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      expects: [%{"name" => "health", "type" => "json"}],
      implementation: [%{"id" => "next", "plugin" => "continue"}],
      after: [
        %{
          "id" => "health-status",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(provided.health)",
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-health"}}
            ]
          }
        }
      ],
      provided: %{"health" => [%{"name" => "db", "ok" => true}]}
    }

    assert {:ok, result} = ApiActions.preview(args, context)
    assert result.response.after.headers["x-health"] == ~s([{"name":"db","ok":true}])
  end
end
