defmodule Alternera.Contract.PipelinesApi.PreviewPipelineTest do
  @moduledoc """
  `POST /api/tenants/:tenant_id/pipelines/preview` runs a pipeline against
  a recorded exchange as the editor's preview does and answers plain JSON;
  an exchange of another tenant is not found.
  """
  use AlterneraWeb.ConnCase, async: true

  alias Alternera.Proxy.HttpExchange
  alias Alternera.TestHelpers

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-Added" => "yes"}}]}
  }

  defp key(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, Atom.to_string(role))

    {:ok, key} =
      Alternera.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "preview",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    key.__metadata__[:plaintext_api_key]
  end

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://preview.example.test/items",
      status_code: 200,
      request_headers: %{"accept" => "application/json"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok":true}),
      response_content_type: "application/json",
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp post_preview(conn, key, tenant_id, data) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> post("/api/tenants/#{tenant_id}/pipelines/preview", Jason.encode!(%{data: data}))
  end

  test "an unsaved pipeline against an exchange", %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    exchange = exchange(tenant)

    conn =
      post_preview(conn, key(tenant, :tenant_admin), tenant.id, %{
        exchange_id: exchange.id,
        host_pattern: "preview.example.test",
        before: [@header],
        implementation: [%{"type" => "upstream"}]
      })

    assert %{"match" => %{"matched?" => true}, "request" => request, "exchange" => %{"id" => id}} =
             json_response(conn, 201)

    assert request["after"]["headers"]["X-Added"] == "yes"
    assert id == exchange.id
  end

  # The steps given run on the exchange as recorded, so a role that may
  # not write pipelines may not choose them.
  test "an unsaved pipeline from a key that may not write pipelines is forbidden", %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    exchange = exchange(tenant)

    body = %{
      exchange_id: exchange.id,
      host_pattern: "preview.example.test",
      before: [@header],
      implementation: [%{"type" => "upstream"}]
    }

    assert post_preview(conn, key(tenant, :log_viewer), tenant.id, body).status == 403
    assert post_preview(conn, key(tenant, :developer), tenant.id, body).status == 201
  end

  test "an exchange of another tenant is not found", %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    other = exchange(TestHelpers.create_tenant())

    conn =
      post_preview(conn, key(tenant, :tenant_admin), tenant.id, %{
        exchange_id: other.id,
        host_pattern: "preview.example.test"
      })

    assert conn.status == 404
  end

  test "no exchange to run against: 400 naming exchange_id", %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    conn = post_preview(conn, key(tenant, :tenant_admin), tenant.id, %{host_pattern: "x"})
    assert %{"errors" => [error]} = json_response(conn, 400)
    assert error["detail"] =~ "exchange_id"
  end
end
