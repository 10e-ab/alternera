defmodule AlterneraWeb.JsonApi.SimulationsApiTest do
  @moduledoc """
  The simulation tools over HTTP, `/api/json/tenants/:tenant_id/simulations`:
  the routes, and that they close with the tenant's feature. What they answer is
  `Mcp.SimulationToolsTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.Accounts.ApiKey
  alias Alternera.SimulatorFixtures

  setup %{conn: conn} do
    ctx = SimulatorFixtures.simulating()

    key =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: ctx.developer.id,
          name: "test key",
          role: :developer,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        },
        authorize?: false
      )
      |> Ash.create!()

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.api+json")
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")

    Map.put(ctx, :conn, conn)
  end

  test "a simulation is made, read and refused over HTTP", ctx do
    base = "/api/json/tenants/#{ctx.tenant.id}"
    path = base <> "/simulations"
    made = ctx.conn |> post(path, %{"data" => %{"name" => "Morning"}}) |> answer()
    assert %{"id" => id, "name" => "Morning"} = made
    assert %{"simulations" => [%{"id" => ^id}]} = ctx.conn |> get(path) |> answer()
    assert %{"name" => "Morning"} = ctx.conn |> get("#{path}/#{id}") |> answer()
    assert %{"runs" => []} = ctx.conn |> get("#{path}/#{id}/runs") |> answer()
    assert %{"saved_requests" => []} = ctx.conn |> get(base <> "/saved-requests") |> answer()

    # It sends nothing yet.
    refused = post(ctx.conn, "#{path}/#{id}/start", %{"data" => %{}})
    assert refused.status == 422
    assert refused.resp_body =~ "Not started."

    SimulatorFixtures.switch_simulator(ctx.tenant, false)
    assert get(ctx.conn, path).status in [403, 404]
  end

  defp answer(conn) do
    assert conn.status in [200, 201], conn.resp_body
    Jason.decode!(conn.resp_body)
  end
end
