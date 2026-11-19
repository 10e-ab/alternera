defmodule AlterneraProxy.Pipelines.ApiExamples.SaveAsTest do
  @moduledoc """
  Save as example's choice of definition (`ApiExamples.SaveAs.find/3`):
  hosts match as every host list of the tenant does (`HostPattern`).
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.ApiDefinitionTools
  alias AlterneraProxy.Pipelines.ApiExamples.SaveAs
  alias AlterneraProxy.TestHelpers

  @document """
  openapi: 3.0.3
  info: {title: Shop, version: "1"}
  paths:
    /orders:
      get:
        responses:
          "200": {description: ok}
  """

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    {:ok, _imported} =
      ApiDefinitionTools
      |> Ash.ActionInput.for_action(
        :import_api_definition,
        %{
          name: "Shop",
          namespace: "shop",
          hosts: ["*.shop.example.com", "admin.example.com"],
          text: @document
        },
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    {:ok, tenant: tenant, actor: actor}
  end

  defp find(ctx, url) do
    SaveAs.find(ctx.tenant.id, ctx.actor, %{
      method: "GET",
      url: url,
      headers: [],
      body: nil,
      response: nil
    })
  end

  test "a suffix covers hosts below it at any depth, never itself", ctx do
    assert {:ok, %{operation: "GET /orders"}} =
             find(ctx, "https://eu.api.Shop.example.com/orders")

    assert {:error, "No API definition covers shop.example.com"} =
             find(ctx, "https://shop.example.com/orders")
  end

  test "an exact host matches in any case and with a trailing dot", ctx do
    assert {:ok, %{operation: "GET /orders"}} = find(ctx, "https://ADMIN.example.com./orders")

    assert {:error, "No API definition covers other.example.com"} =
             find(ctx, "https://other.example.com/orders")
  end
end
