defmodule AlterneraWeb.ImportGroupsTest do
  @moduledoc """
  The groups an import can leave out (`include_<group>=false`): a name the
  server does not know is refused, so that a client out of step with it is
  told instead of importing what it meant to leave out, and
  `GET …/import/groups` lists the names, which is where the CLI reads its
  `--only` and `--skip` from.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Exporter
  alias Alternera.ExportImport.Importer

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant, %{role: :tenant_admin})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Group Test",
        "type" => "mock"
      })

    %{conn: conn, tenant: tenant, yaml: yaml}
  end

  for route <- ~w(validate apply) do
    test "#{route} refuses a group it does not know", %{conn: conn, tenant: tenant, yaml: yaml} do
      conn =
        post(conn, "/api/tenants/#{tenant.id}/import/#{unquote(route)}", %{
          "data" => yaml,
          "include_proxy_users" => "false"
        })

      assert %{"error" => error} = json_response(conn, 400)
      assert error =~ "include_proxy_users"
      assert error =~ "include_clients"
    end
  end

  test "the groups are listed, each an include option", %{conn: conn, tenant: tenant} do
    assert %{"data" => %{"groups" => groups, "modes" => modes}} =
             conn |> get("/api/tenants/#{tenant.id}/import/groups") |> json_response(200)

    assert groups == Enum.map(Importer.groups(), &to_string/1)
    assert "clients" in groups and "specs" in groups
    assert modes == ~w(create_only update_existing overwrite_all)
  end

  test "every group left out imports nothing", %{conn: conn, tenant: tenant, yaml: yaml} do
    left_out = Map.new(Importer.groups(), &{"include_#{&1}", false})

    assert %{"data" => %{"results" => results}} =
             conn
             |> post("/api/tenants/#{tenant.id}/import/apply", Map.put(left_out, "data", yaml))
             |> json_response(200)

    assert results["tests"]["created"] == 0
  end
end
