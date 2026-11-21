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

  describe "request_of/1" do
    test "a stored body file larger than the tenant inspects is not read", %{tenant: tenant} do
      max = AlterneraProxy.Settings.get_body_inspect_max_bytes(tenant.id)
      # Inside the storage root, which `BodyStorage` reads from.
      dir =
        Path.join([AlterneraProxy.BodyStorage.storage_root(), "tenants", tenant.id, "save-as"])

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      large = Path.join(dir, "large.body")
      small = Path.join(dir, "small.body")
      File.write!(large, :binary.copy("x", max + 1))
      File.write!(small, "[]")

      exchange = fn path ->
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://admin.example.com/orders",
          request_headers: %{},
          response_headers: %{"content-type" => ["application/json"]},
          status_code: 200,
          request_text_body: nil,
          request_binary_body: nil,
          request_body_file_path: nil,
          response_text_body: nil,
          response_binary_body: nil,
          # Recorded without its size, as a spilled file can be.
          response_body_size: 0,
          response_storage_type: :file,
          response_body_file_path: path
        }
      end

      assert %{response: %{body: nil}} = SaveAs.request_of(exchange.(large))
      assert %{response: %{body: "[]"}} = SaveAs.request_of(exchange.(small))
    end
  end
end
