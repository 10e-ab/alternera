defmodule ReactiveProxy.Contract.EnvironmentsApi.UpdateTest do
  @moduledoc """
  Contract tests for PATCH /api/tenants/:tenant_id/environments/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use ReactiveProxyWeb.ConnCase, async: true

  describe "PATCH /api/tenants/:tenant_id/environments/:id" do
    setup %{conn: conn} do
      tenant = ReactiveProxy.TestHelpers.create_tenant()

      admin_user =
        ReactiveProxy.TestHelpers.create_user(%{
          is_super_admin: true,
          current_tenant_id: tenant.id
        })

      {:ok, api_key} =
        ReactiveProxy.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            user_id: admin_user.id,
            name: "Test API Key",
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id)

      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      {:ok, env} =
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Original"}, tenant: tenant.id)
        |> Ash.create(tenant: tenant.id)

      {:ok, tenant_id: tenant.id, conn: conn, env: env}
    end

    test "updates environment name", %{conn: conn, tenant_id: tenant_id, env: env} do
      params = %{
        "data" => %{
          "type" => "environment",
          "id" => env.id,
          "attributes" => %{
            "name" => "Updated Name"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/environments/#{env.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "Updated Name"
    end

    test "updates environment description", %{conn: conn, tenant_id: tenant_id, env: env} do
      params = %{
        "data" => %{
          "type" => "environment",
          "id" => env.id,
          "attributes" => %{
            "description" => "New description"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/environments/#{env.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["description"] == "New description"
    end

    test "updates environment color", %{conn: conn, tenant_id: tenant_id, env: env} do
      params = %{
        "data" => %{
          "type" => "environment",
          "id" => env.id,
          "attributes" => %{
            "color" => "#3B82F6"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/environments/#{env.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["color"] == "#3B82F6"
    end

    test "validates unique name on update", %{conn: conn, tenant_id: tenant_id, env: env} do
      {:ok, _other} =
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Taken"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id)

      params = %{
        "data" => %{
          "type" => "environment",
          "id" => env.id,
          "attributes" => %{
            "name" => "Taken"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/environments/#{env.id}", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "returns 404 for non-existent environment", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      params = %{
        "data" => %{
          "type" => "environment",
          "id" => non_existent_id,
          "attributes" => %{
            "name" => "Won't Work"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/environments/#{non_existent_id}", params)

      assert json_response(conn, 404)
    end
  end
end
