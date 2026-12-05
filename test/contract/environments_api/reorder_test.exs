defmodule Alternera.Contract.EnvironmentsApi.ReorderTest do
  @moduledoc """
  Contract tests for POST /api/tenants/:tenant_id/environments/reorder: the
  tenant's environments in a new order, every id once, the built-in Saved
  environment first.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.Testing.Environment

  setup %{conn: conn} do
    tenant = Alternera.TestHelpers.create_tenant()

    admin_user =
      Alternera.TestHelpers.create_user(%{
        is_super_admin: true,
        current_tenant_id: tenant.id
      })

    {:ok, api_key} =
      Alternera.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin_user.id,
          name: "Test API Key",
          role: :super_admin,
          expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn =
      put_req_header(conn, "authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")

    envs = for name <- ~w(Dev QA Prod), do: create_env(tenant.id, name)
    {:ok, saved} = Environment.saved(tenant.id)

    {:ok, tenant_id: tenant.id, conn: conn, envs: envs, saved: saved}
  end

  defp create_env(tenant_id, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant_id)
    |> Ash.create!(authorize?: false, tenant: tenant_id)
  end

  defp reorder(conn, tenant_id, ids) do
    conn
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post("/api/tenants/#{tenant_id}/environments/reorder", Jason.encode!(%{data: %{ids: ids}}))
  end

  defp listed(conn, tenant_id) do
    conn
    |> put_req_header("accept", "application/vnd.api+json")
    |> get("/api/tenants/#{tenant_id}/environments")
    |> json_response(200)
    |> Map.fetch!("data")
    |> Enum.map(&{&1["attributes"]["name"], &1["attributes"]["position"]})
  end

  test "a new environment goes last", %{conn: conn, tenant_id: tenant_id} do
    assert listed(conn, tenant_id) == [{"Saved", 1}, {"Dev", 2}, {"QA", 3}, {"Prod", 4}]
  end

  test "sets the order and the list follows it", %{
    conn: conn,
    tenant_id: tenant_id,
    envs: envs,
    saved: saved
  } do
    [dev, qa, prod] = envs
    ids = [saved.id, prod.id, dev.id, qa.id]

    assert json_response(reorder(conn, tenant_id, ids), 201) == ids
    assert listed(conn, tenant_id) == [{"Saved", 1}, {"Prod", 2}, {"Dev", 3}, {"QA", 4}]
  end

  test "puts Saved first wherever the order lists it", %{
    conn: conn,
    tenant_id: tenant_id,
    envs: [dev, qa, prod],
    saved: saved
  } do
    conn = reorder(conn, tenant_id, [prod.id, dev.id, saved.id, qa.id])

    assert json_response(conn, 201) == [saved.id, prod.id, dev.id, qa.id]

    assert listed(build_conn_like(conn), tenant_id) ==
             [{"Saved", 1}, {"Prod", 2}, {"Dev", 3}, {"QA", 4}]
  end

  test "refuses an order that leaves an environment out", %{
    conn: conn,
    tenant_id: tenant_id,
    envs: [dev, qa, _prod]
  } do
    conn = reorder(conn, tenant_id, [qa.id, dev.id])

    assert conn.status in [400, 422]

    assert listed(build_conn_like(conn), tenant_id) ==
             [{"Saved", 1}, {"Dev", 2}, {"QA", 3}, {"Prod", 4}]
  end

  test "refuses an order that names one twice", %{
    conn: conn,
    tenant_id: tenant_id,
    envs: [dev, qa, prod]
  } do
    conn = reorder(conn, tenant_id, [dev.id, qa.id, prod.id, dev.id])
    assert conn.status in [400, 422]
  end

  # A fresh conn with the same credentials for the read after a failed write.
  defp build_conn_like(conn) do
    [auth] = get_req_header(conn, "authorization")
    put_req_header(build_conn(), "authorization", auth)
  end
end
