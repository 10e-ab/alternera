defmodule AlterneraWeb.ImportLeaveOutsTest do
  @moduledoc """
  The import API and MCP's `import_validate` / `import_apply` leave single
  schemas and API definitions out by name (`leave_out_schemas`,
  `leave_out_api_definitions`), as the import page's pick lists do.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Archive
  alias Alternera.Mcp.VersionTools
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Schema
  alias Alternera.SettingsCache
  alias Ash.Resource.Info

  setup %{conn: conn} do
    source = create_tenant()
    target = create_tenant()
    SettingsCache.update_tenant_settings_sync(source.id, source)
    SettingsCache.update_tenant_settings_sync(target.id, target)

    {:ok, schema} =
      Schema.create(
        %{tenant_id: source.id, name: "shop/Order", body: %{"type" => "object"}},
        authorize?: false,
        tenant: source.id
      )

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: source.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        authorize?: false,
        tenant: source.id
      )

    {:ok, zip} =
      Archive.create_archive([], [], source,
        include_settings: false,
        schemas: [schema],
        api_definitions: [definition]
      )

    user = create_user(%{})
    create_membership(user, target, "tenant_admin")
    key = create_api_key(user, target, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("accept", "application/json")

    %{conn: conn, target: target, zip: zip, actor: member_with_key(target, :tenant_admin)}
  end

  defp post_import(conn, target, path, zip, extra) do
    params = Map.merge(%{"data" => zip, "import_mode" => "create_only"}, extra)
    post(conn, "/api/tenants/#{target.id}/import/#{path}", params)
  end

  defp names(model, target) do
    {:ok, rows} = model.list_for_tenant(target.id, authorize?: false, tenant: target.id)
    rows |> Enum.map(& &1.name) |> Enum.sort()
  end

  defp left_out(changes, type) do
    for %{"resource_type" => ^type} = change <- changes, do: {change["name"], change["left_out"]}
  end

  test "the API previews and applies with a definition left out", ctx do
    leave_out = %{"leave_out_api_definitions" => ["Shop"]}

    preview = post_import(ctx.conn, ctx.target, "validate", ctx.zip, leave_out)
    assert %{"data" => %{"valid" => true, "changes" => changes}} = json_response(preview, 200)
    assert left_out(changes, "api_definition") == [{"Shop", true}]
    assert left_out(changes, "schema") == [{"shop/Order", false}]

    applied = post_import(ctx.conn, ctx.target, "apply", ctx.zip, leave_out)
    assert %{"data" => %{"results" => results}} = json_response(applied, 200)
    assert results["api_definitions"]["created"] == 0
    assert results["schemas"]["created"] == 1
    # The schema's namespace gets a schema library of its own instead.
    refute "Shop" in names(ApiDefinition, ctx.target)
    assert names(Schema, ctx.target) == ["shop/Order"]
  end

  test "a multipart upload passes the names as a JSON list", ctx do
    leave_out = %{"leave_out_schemas" => ~s(["shop/Order"])}

    applied = post_import(ctx.conn, ctx.target, "apply", ctx.zip, leave_out)
    assert %{"data" => %{"results" => results}} = json_response(applied, 200)
    assert results["schemas"]["created"] == 0
    assert names(Schema, ctx.target) == []
  end

  test "one name as plain text, and null leaves nothing out", ctx do
    applied =
      post_import(ctx.conn, ctx.target, "apply", ctx.zip, %{
        "leave_out_api_definitions" => "Shop",
        "leave_out_schemas" => nil
      })

    assert %{"data" => %{"results" => results}} = json_response(applied, 200)
    assert results["api_definitions"]["created"] == 0
    assert results["schemas"]["created"] == 1
  end

  test "a leave-out that is not a list of names is a 400 naming its shape only", ctx do
    secret = String.duplicate("x", 5_000)

    for {value, shape} <- [
          {[1, 2], "a list holding something other than text"},
          {%{"a" => secret}, "an object"},
          {"[not json", "text that is not a JSON list"},
          {true, "a number or a boolean"}
        ] do
      conn = post_import(ctx.conn, ctx.target, "apply", ctx.zip, %{"leave_out_schemas" => value})
      assert %{"error" => error} = json_response(conn, 400)
      assert error == "Invalid leave_out_schemas: expected a list of names, got #{shape}"
    end

    assert names(Schema, ctx.target) == []
  end

  test "MCP import_validate and import_apply take the same names", ctx do
    args = %{data: Base.encode64(ctx.zip), leave_out_api_definitions: ["Shop"]}

    run = fn action ->
      VersionTools
      |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.target.id)
      |> Ash.run_action()
    end

    assert {:ok, preview} = run.(:import_validate)

    assert [%{name: "Shop", left_out: true}] =
             Enum.filter(preview.changes, &(&1.resource_type == "api_definition"))

    assert {:ok, results} = run.(:import_apply)
    assert results.api_definitions.created == 0
    # The schema's namespace gets a schema library of its own instead.
    refute "Shop" in names(ApiDefinition, ctx.target)
    assert names(Schema, ctx.target) == ["shop/Order"]
  end

  test "MCP import_validate takes import_apply's include choices, and previews that import",
       ctx do
    args = %{data: Base.encode64(ctx.zip), include_api_definitions: false}

    run = fn action ->
      VersionTools
      |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.target.id)
      |> Ash.run_action()
    end

    assert {:ok, preview} = run.(:import_validate)

    assert [%{name: "Shop", left_out: true}] =
             Enum.filter(preview.changes, &(&1.resource_type == "api_definition"))

    assert {:ok, results} = run.(:import_apply)
    assert results.api_definitions.created == 0

    # Every include argument of the apply is one of the preview's.
    includes = fn action ->
      for argument <- Info.action(VersionTools, action).arguments,
          String.starts_with?(to_string(argument.name), "include_"),
          do: argument.name
    end

    assert includes.(:import_validate) == includes.(:import_apply)
    assert :include_alert_rules in includes.(:import_validate)
  end

  test "MCP takes null as nothing left out", ctx do
    args = %{data: Base.encode64(ctx.zip), leave_out_schemas: nil, leave_out_api_definitions: nil}

    assert {:ok, preview} =
             VersionTools
             |> Ash.ActionInput.for_action(:import_validate, args,
               actor: ctx.actor,
               tenant: ctx.target.id
             )
             |> Ash.run_action()

    assert Enum.all?(preview.changes, &(&1[:left_out] != true))
  end
end
