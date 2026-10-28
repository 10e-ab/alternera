defmodule AlterneraProxy.Contract.PipelinesApi.UpdatePipelineTest do
  use AlterneraProxyWeb.ConnCase, async: true
  import AlterneraProxy.PipelineFactory

  describe "PATCH /api/tenants/:tenant_id/pipelines/:pipeline_id" do
    setup %{conn: conn} do
      # Create tenant first
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      # Create admin user to bypass authorization
      admin_user =
        AlterneraProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      # Create API key for authentication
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

      # Get the plaintext API key from metadata
      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      # Add API key to request headers (Authorization header with Bearer prefix)
      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      pipeline =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "Original Pipeline",
          host_pattern: "original.com",
          priority: 50,
          enabled: true
        })

      {:ok, tenant_id: tenant.id, pipeline: pipeline, conn: conn, admin_user: admin_user}
    end

    test "updates an existing pipeline", %{conn: conn, tenant_id: tenant_id, pipeline: pipeline} do
      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "name" => "Updated Pipeline",
            "host_pattern" => "updated.com",
            "priority" => 25,
            "enabled" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "Updated Pipeline"
      assert json["data"]["attributes"]["host_pattern"] == "updated.com"
      assert json["data"]["attributes"]["priority"] == 25
      assert json["data"]["attributes"]["enabled"] == false
    end

    test "partial update preserves other fields", %{
      conn: conn,
      tenant_id: tenant_id,
      pipeline: pipeline
    } do
      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "priority" => 10
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["priority"] == 10
      assert json["data"]["attributes"]["name"] == "Original Pipeline"
      assert json["data"]["attributes"]["host_pattern"] == "original.com"
    end

    test "validates unique name within tenant", %{
      conn: conn,
      tenant_id: tenant_id,
      pipeline: pipeline
    } do
      insert_pipeline(%{tenant_id: tenant_id, name: "Another Pipeline"})

      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "name" => "Another Pipeline"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/pipelines/#{pipeline.id}", params)

      assert json = json_response(conn, 400)
      assert [%{"source" => %{"pointer" => "/data/attributes/name"}} | _] = json["errors"]
    end

    test "returns 404 for non-existent pipeline", %{conn: conn, tenant_id: tenant_id} do
      fake_id = Ecto.UUID.generate()

      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "name" => "Update"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/pipelines/#{fake_id}", params)

      assert json_response(conn, 404)
    end

    test "returns 404 when updating pipeline from different tenant", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant().id
      other_pipeline = insert_pipeline(%{tenant_id: other_tenant, name: "Other Tenant Pipeline"})

      params = %{
        "data" => %{
          "type" => "pipeline",
          "attributes" => %{
            "name" => "Update"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/pipelines/#{other_pipeline.id}", params)

      assert json_response(conn, 404)
    end
  end
end
