defmodule AlterneraWeb.JsonApi.CompareTrafficTest do
  @moduledoc """
  `POST /api/json/tenants/:tenant_id/pipelines/compare-traffic`: the
  `compare_traffic_with_pipeline` tool over HTTP. What it answers is
  `Mcp.FlowCompareToolsTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.ListFixtures, only: [create_http_exchange: 2]
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Accounts.ApiKey
  alias Alternera.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "Orders (new)",
      host_pattern: "new.example.com",
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 202, "content_type" => "text/plain", "body" => "ok"}
        }
      ]
    })

    at = DateTime.add(DateTime.utc_now(), -300, :second)

    exchange =
      create_http_exchange(tenant, %{
        direction: :reverse,
        url: "https://old.example.com/orders",
        correlation_id: "order-1",
        status_code: 200,
        requested_at: at,
        responded_at: at
      })

    {:ok,
     conn: put_req_header(conn, "content-type", "application/vnd.api+json"),
     tenant: tenant,
     exchange: exchange}
  end

  defp compare(ctx, conn, data) do
    data = Map.merge(%{"exchange_id" => ctx.exchange.id, "pipeline" => "Orders (new)"}, data)
    post(conn, "/api/json/tenants/#{ctx.tenant.id}/pipelines/compare-traffic", %{"data" => data})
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

  test "answers what differs to a key, and nothing without one", ctx do
    assert compare(ctx, ctx.conn, %{}).status == 401

    user = TestHelpers.create_user(%{current_tenant_id: ctx.tenant.id})
    conn = put_req_header(ctx.conn, "authorization", "Bearer #{mint_api_key(user)}")

    one = conn |> then(&compare(ctx, &1, %{})) |> json_response(201)
    assert %{"result" => "different", "answer" => [status | _]} = one
    assert %{"part" => "Status", "old" => "200", "new" => "202"} = status

    refused = compare(ctx, conn, %{"requests" => 101})
    assert refused.status == 400
  end
end
