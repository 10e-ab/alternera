defmodule AlterneraProxy.Contract.PipelinesApi.GetPipelineTest do
  @moduledoc """
  `GET /api/tenants/:tenant_id/pipelines/:id` returns one pipeline as a
  JSON:API `pipeline` resource, with its sections and labels as stored, and
  404s for an unknown id or a pipeline of another tenant.
  """
  use AlterneraProxyWeb.ConnCase, async: true
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Pipelines.Pipeline

  @step %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  describe "GET /api/tenants/:tenant_id/pipelines/:pipeline_id" do
    setup %{conn: conn} do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      admin_user =
        AlterneraProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      {:ok, api_key} =
        AlterneraProxy.Accounts.ApiKey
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
        put_req_header(
          conn,
          "authorization",
          "Bearer #{api_key.__metadata__[:plaintext_api_key]}"
        )

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "Fetched Pipeline",
          description: "Read back by id",
          host_pattern: "fetched.example.com",
          priority: 30,
          enabled: true,
          conditions: [%{"type" => "path", "operator" => "starts_with", "pattern" => "/api"}],
          implementation: [%{"id" => "continue", "plugin" => "continue"}],
          after: [@step],
          labels: %{"team" => "payments"}
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, tenant_id: tenant.id, pipeline: pipeline, conn: conn}
    end

    test "returns the pipeline with its sections and labels", %{
      conn: conn,
      tenant_id: tenant_id,
      pipeline: pipeline
    } do
      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}")

      assert %{"data" => data} = json_response(conn, 200)
      assert data["id"] == pipeline.id
      assert data["type"] == "pipeline"

      attributes = data["attributes"]
      assert attributes["name"] == "Fetched Pipeline"
      assert attributes["description"] == "Read back by id"
      assert attributes["host_pattern"] == "fetched.example.com"
      assert attributes["priority"] == 30
      assert attributes["enabled"] == true
      assert [%{"type" => "path", "pattern" => "/api"}] = attributes["conditions"]
      # The sections (the Continue pivot, then the response step in After)
      # replace on_receive, on_send and continue.
      assert attributes["before"] == []
      assert [%{"id" => "continue", "plugin" => "continue"}] = attributes["implementation"]
      assert [step] = attributes["after"]
      assert step == Map.put(@step, "id", "rewrite-1")
      refute Map.has_key?(attributes, "on_receive")
      refute Map.has_key?(attributes, "on_send")
      refute Map.has_key?(attributes, "continue")
      refute Map.has_key?(attributes, "flow")
      assert attributes["on_error"] == []
      assert attributes["deadline_ms"] == 10_000
      refute Map.has_key?(attributes, "steps")
      assert attributes["labels"] == %{"team" => "payments"}
    end

    test "callers is a field asked for by name, not sent by default", %{
      conn: conn,
      tenant_id: tenant_id,
      pipeline: _pipeline
    } do
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant_id,
          name: "Callee",
          host_pattern: "callee.example.com",
          implementation: [@step]
        })
        |> Ash.create!(authorize?: false, tenant: tenant_id)

      caller =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant_id,
          name: "Caller",
          host_pattern: "caller.example.com",
          before: [%{"plugin" => "call", "settings" => %{"pipeline_id" => pipeline.id}}],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        })
        |> Ash.create!(authorize?: false, tenant: tenant_id)

      plain = get(conn, "/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}")
      refute Map.has_key?(json_response(plain, 200)["data"]["attributes"], "callers")

      asked =
        get(
          conn,
          "/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}?fields[pipeline]=name,callers"
        )

      assert %{"callers" => [%{"id" => id, "name" => "Caller"}]} =
               json_response(asked, 200)["data"]["attributes"]

      assert id == caller.id
    end

    test "returns 404 for an unknown id", %{conn: conn, tenant_id: tenant_id} do
      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines/#{Ecto.UUID.generate()}")
      assert json_response(conn, 404)
    end

    test "returns 404 for a pipeline of another tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant_id = AlterneraProxy.TestHelpers.create_tenant().id
      other = insert_pipeline(%{tenant_id: other_tenant_id, name: "Other Tenant Pipeline"})

      conn = get(conn, "/api/tenants/#{tenant_id}/pipelines/#{other.id}")
      assert json_response(conn, 404)
    end
  end
end
