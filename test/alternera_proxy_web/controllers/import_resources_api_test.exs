defmodule AlterneraProxyWeb.ImportResourcesApiTest do
  @moduledoc """
  Resource-package records (spec 069, format 18) through the import API and
  MCP: `include_resources` leaves them out of an apply, and MCP's
  `export_all` writes them as the Export All download does.
  """
  # async: false — the lookup cache an import clears is the node's.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.{Archive, ResourceRecords}
  alias AlterneraProxy.Mcp.VersionTools
  alias AlterneraProxy.Resources.{Records, Registry}
  alias AlterneraProxy.SettingsCache

  setup %{conn: conn} do
    source = create_tenant()
    target = create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    {:ok, _} =
      Records.create(
        Registry.get("finance.currency"),
        %{tenant_id: source.id, actor: %{system: true}},
        %{code: "SEK", name: "Krona", decimals: 2}
      )

    {:ok, docs} = ResourceRecords.export(source.id)
    {:ok, zip} = Archive.create_archive([], [], source, resource_records: docs)

    user = create_user(%{})
    create_membership(user, target, "tenant_admin")
    key = create_api_key(user, target, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("accept", "application/json")

    %{
      conn: conn,
      source: source,
      target: target,
      zip: zip,
      actor: member_with_key(target, :tenant_admin)
    }
  end

  defp currencies(tenant) do
    {:ok, %{records: records}} =
      Records.list(Registry.get("finance.currency"), %{
        tenant_id: tenant.id,
        actor: %{system: true}
      })

    Enum.map(records, & &1.code)
  end

  defp apply_api(ctx, extra) do
    params = Map.merge(%{"data" => ctx.zip, "import_mode" => "create_only"}, extra)
    conn = post(ctx.conn, "/api/tenants/#{ctx.target.id}/import/apply", params)
    json_response(conn, 200)["data"]["results"]
  end

  defp mcp(action, args, tenant, actor) do
    VersionTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "the API applies the records, and include_resources false leaves them out", ctx do
    results = apply_api(ctx, %{"include_resources" => "false"})
    assert results["resources"] == %{}
    assert currencies(ctx.target) == []

    results = apply_api(ctx, %{})
    assert %{"created" => 1} = results["resources"]["finance.currency"]
    assert currencies(ctx.target) == ["SEK"]
  end

  test "MCP import_apply takes include_resources", ctx do
    args = %{data: Base.encode64(ctx.zip), mode: "create_only", include_resources: false}
    assert {:ok, results} = mcp(:import_apply, args, ctx.target, ctx.actor)
    assert results.resources == %{}
    assert currencies(ctx.target) == []

    assert {:ok, results} =
             mcp(:import_apply, %{args | include_resources: true}, ctx.target, ctx.actor)

    assert %{created: 1} = results.resources["finance.currency"]
  end

  test "MCP export_all writes the records", ctx do
    actor = member_with_key(ctx.source, :tenant_admin)
    assert {:ok, %{data: data, resource_records: 1}} = mcp(:export_all, %{}, ctx.source, actor)

    {:ok, files} = :zip.unzip(Base.decode64!(data), [:memory])
    names = Enum.map(files, fn {name, _} -> to_string(name) end)
    assert "resources/finance.currency.json" in names
  end
end
