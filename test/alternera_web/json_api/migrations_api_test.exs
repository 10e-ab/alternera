defmodule AlterneraWeb.JsonApi.MigrationsApiTest do
  @moduledoc """
  The migration tools over HTTP, `/api/json/tenants/:tenant_id/migrations`:
  the routes, and that they close with the tenant's feature. What they answer is
  `Mcp.MigrationToolsTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.ReverseProxyTestHelpers, only: [create_reverse_site!: 2]

  alias Alternera.Accounts.ApiKey
  alias Alternera.MaskingFixtures
  alias Alternera.TenantFeatures
  alias Alternera.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin", %{name: "Admin"})
    host = "old-#{System.unique_integer([:positive])}.example.com"
    create_reverse_site!(tenant, hostname: host, upstream_port: 9)

    key =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin.id,
          name: "test key",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        },
        authorize?: false
      )
      |> Ash.create!()

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.api+json")
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")

    %{conn: conn, tenant: tenant, admin: admin, host: host}
  end

  test "a migration is made, read and refused over HTTP", ctx do
    path = "/api/json/tenants/#{ctx.tenant.id}/migrations"
    data = %{"data" => %{"name" => "Orders", "sites" => [ctx.host]}}
    assert %{"name" => "Orders", "id" => id} = ctx.conn |> post(path, data) |> answer()
    assert %{"migrations" => [%{"id" => ^id}]} = ctx.conn |> get(path) |> answer()
    assert %{"differences" => []} = ctx.conn |> get("#{path}/#{id}") |> answer()

    switch = %{"data" => %{"environment" => "Live", "to" => "new_pipeline"}}
    refused = post(ctx.conn, "#{path}/#{id}/switch", switch)
    assert refused.status == 422
    assert refused.resp_body =~ "Add the new pipeline first."

    {:ok, _tenant} = TenantFeatures.put(ctx.tenant, :migrations, false, ctx.admin)
    assert get(ctx.conn, path).status in [403, 404]
  end

  defp answer(conn) do
    assert conn.status in [200, 201], conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
