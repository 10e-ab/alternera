defmodule AlterneraProxyWeb.JsonApi.PipelinesExpectedUpdatedAtTest do
  @moduledoc """
  JSON:API contract for `expected_updated_at` on
  `PATCH /api/json/tenants/:tenant_id/pipelines/:id`: a matching value is
  accepted, a stale one is refused naming the current `updated_at`.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn =
      conn
      |> put_req_header("content-type", "application/vnd.api+json")
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin)}")

    {:ok, conn: conn, tenant: tenant, pipeline: pipeline}
  end

  defp patch_pipeline(ctx, attributes) do
    patch(
      ctx.conn,
      "/api/json/tenants/#{ctx.tenant.id}/pipelines/#{ctx.pipeline.id}",
      %{"data" => %{"type" => "pipeline", "id" => ctx.pipeline.id, "attributes" => attributes}}
    )
  end

  test "a matching expected_updated_at is accepted", ctx do
    conn =
      patch_pipeline(ctx, %{
        "name" => "q",
        "expected_updated_at" => DateTime.to_iso8601(ctx.pipeline.updated_at)
      })

    assert json_response(conn, 200)["data"]["attributes"]["name"] == "q"
  end

  test "a stale one is refused", ctx do
    stale = DateTime.add(ctx.pipeline.updated_at, -5, :second)

    conn =
      patch_pipeline(ctx, %{"name" => "q", "expected_updated_at" => DateTime.to_iso8601(stale)})

    assert [error] = json_response(conn, 409)["errors"]
    assert error["code"] == "stale"
    assert error["source"]["pointer"] == "/data/attributes/expected_updated_at"
    assert error["meta"]["updated_at"] == DateTime.to_iso8601(ctx.pipeline.updated_at)
    assert error["detail"] =~ "after you read it"
  end

  defp mint_api_key(user) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end
end
