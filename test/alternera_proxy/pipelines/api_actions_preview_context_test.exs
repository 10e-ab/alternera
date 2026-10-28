defmodule AlterneraProxy.Pipelines.ApiActionsPreviewContextTest do
  @moduledoc """
  `ApiActions.preview/2` (the MCP tool `preview_pipeline`) with
  `context_values` (spec 063 E7): the context the pipelines around the
  previewed one wrote, which every one of its steps reads; without them a
  context read reads missing.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :log_viewer)

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://preview.example.test/ctx/a",
        status_code: 200,
        request_headers: %{},
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "upstream",
        response_content_type: "text/plain",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, exchange: exchange, context: %{actor: actor, tenant: tenant.id}}
  end

  defp reader(exchange),
    do: %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "id=[${context.request_id}]"}
        }
      ]
    }

  test "the given context is what the steps read", %{exchange: exchange, context: context} do
    arguments = Map.put(reader(exchange), :context_values, %{"request_id" => "r1"})
    assert {:ok, result} = ApiActions.preview(arguments, context)
    assert Jason.encode!(result) =~ "id=[r1]"
  end

  test "without it a context read reads missing", %{exchange: exchange, context: context} do
    assert {:ok, result} = ApiActions.preview(reader(exchange), context)
    assert Jason.encode!(result) =~ "id=[]"
  end
end
