defmodule AlterneraProxy.Contract.PipelinesApi.MatchTestAndDescribeTest do
  @moduledoc """
  `POST /api/tenants/:tenant_id/pipelines/match-test` runs a request
  through the tenant's pipelines as the editor's match tester does, and
  `GET /api/tenants/:tenant_id/pipelines/describe` returns the plugin
  catalogue and the vocabulary (`Pipelines.Catalogue`). Both are reads any
  member may make.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.TestHelpers

  defp key(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, Atom.to_string(role))

    {:ok, key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "k",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    key.__metadata__[:plaintext_api_key]
  end

  defp authed(conn, key) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  test "match-test: the matching pipelines with their steps", %{conn: conn} do
    tenant = TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "shop",
        host_pattern: "shop.example.test",
        enabled: true,
        before: [
          %{
            "plugin" => "rewrite",
            "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Shop" => "1"}}]}
          }
        ],
        implementation: [%{"plugin" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn =
      conn
      |> authed(key(tenant, :log_viewer))
      |> post(
        "/api/tenants/#{tenant.id}/pipelines/match-test",
        Jason.encode!(%{data: %{url: "https://shop.example.test/cart", pipeline_id: pipeline.id}})
      )

    assert %{"matched" => true, "pipelines" => [applied], "transformed" => transformed} =
             json_response(conn, 201)

    assert applied["id"] == pipeline.id
    assert transformed["headers"]["X-Shop"] == "1"
  end

  test "match-test: a relative URL is 400", %{conn: conn} do
    tenant = TestHelpers.create_tenant()

    conn =
      conn
      |> authed(key(tenant, :tenant_admin))
      |> post(
        "/api/tenants/#{tenant.id}/pipelines/match-test",
        Jason.encode!(%{data: %{url: "/x"}})
      )

    assert %{"errors" => [_]} = json_response(conn, 400)
  end

  test "describe: the catalogue, as the MCP tool returns it", %{conn: conn} do
    tenant = TestHelpers.create_tenant()

    conn =
      conn
      |> authed(key(tenant, :log_viewer))
      |> get("/api/tenants/#{tenant.id}/pipelines/describe")

    assert %{"plugins" => plugins, "vocabulary" => vocabulary} = json_response(conn, 200)

    assert Enum.map(plugins, & &1["id"]) ==
             Enum.map(PluginRegistry.all(), & &1.__plugin__().id)

    assert %{"locations" => _, "conditions" => _, "error_types" => _, "limits" => _} = vocabulary
  end

  test "a pipeline is still read by id beside the describe route", %{conn: conn} do
    tenant = TestHelpers.create_tenant()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p",
        host_pattern: "p.test"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn =
      conn
      |> authed(key(tenant, :log_viewer))
      |> get("/api/tenants/#{tenant.id}/pipelines/#{pipeline.id}")

    assert %{"data" => %{"id" => id}} = json_response(conn, 200)
    assert id == pipeline.id
  end
end
