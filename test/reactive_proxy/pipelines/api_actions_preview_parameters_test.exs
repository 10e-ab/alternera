defmodule ReactiveProxy.Pipelines.ApiActionsPreviewParametersTest do
  @moduledoc """
  `ApiActions.preview/2` (the MCP tool `preview_pipeline`, the JSON:API
  preview route) with the values a preview stands in for (spec 059
  FR-044): `inputs`, the parameters of a pipeline another calls, bound as
  a call binds them (a missing required one is `input_error`), and
  `wrapper_values`, what the pipelines inside a wrapper write to its
  wrapper parameters (spec 059 Q10), put in at its Continue and read by
  the wrapper as `input`, a default standing in for one not given.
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

  defp wrapper(exchange, parameter),
    do: %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      parameters: [
        Map.merge(%{"name" => "health", "type" => "json", "kind" => "wrapper"}, parameter)
      ],
      implementation: [%{"id" => "next", "plugin" => "continue"}],
      after: [
        %{
          "id" => "health-status",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => "return json.encode(input.health)",
            "targets" => [
              %{"output" => "body", "to" => %{"in" => "response_headers", "name" => "x-health"}}
            ]
          }
        }
      ]
    }

  test "wrapper_values: a wrapper's After reads the values given as input", %{
    exchange: exchange,
    context: context
  } do
    args =
      exchange
      |> wrapper(%{})
      |> Map.put(:wrapper_values, %{"health" => [%{"name" => "db", "ok" => true}]})

    assert {:ok, result} = ApiActions.preview(args, context)
    assert result.response.after.headers["x-health"] == ~s([{"name":"db","ok":true}])
  end

  test "wrapper_values: a wrapper parameter not given reads as its default", %{
    exchange: exchange,
    context: context
  } do
    args = wrapper(exchange, %{"default" => ~s({"db":"assumed"})})

    assert {:ok, result} = ApiActions.preview(args, context)
    assert result.response.after.headers["x-health"] == ~s({"db":"assumed"})
  end
end
