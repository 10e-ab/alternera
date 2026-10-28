defmodule AlterneraProxy.Contract.VariablesApi.UpdateTest do
  @moduledoc """
  Contract tests for PATCH /api/tenants/:tenant_id/variables/:id

  Verifies the API contract from specs/015-add-environments-and/contracts/variables-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "PATCH /api/tenants/:tenant_id/variables/:id" do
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

      plaintext_key = api_key.__metadata__[:plaintext_api_key]

      conn =
        conn
        |> put_req_header("authorization", "Bearer #{plaintext_key}")

      {:ok, var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "ORIGINAL_KEY", value: "original-value", is_global: true},
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      {:ok, tenant_id: tenant.id, conn: conn, var: var}
    end

    test "updates variable value", %{conn: conn, tenant_id: tenant_id, var: var} do
      params = %{
        "data" => %{
          "type" => "variable",
          "id" => var.id,
          "attributes" => %{
            "value" => "new-value"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{var.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["display_value"] == "new-value"
    end

    test "updates variable description", %{conn: conn, tenant_id: tenant_id, var: var} do
      params = %{
        "data" => %{
          "type" => "variable",
          "id" => var.id,
          "attributes" => %{
            "description" => "New description"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{var.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["description"] == "New description"
    end

    test "changes variable to secret", %{conn: conn, tenant_id: tenant_id, var: var} do
      params = %{
        "data" => %{
          "type" => "variable",
          "id" => var.id,
          "attributes" => %{
            "is_secret" => true
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{var.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["is_secret"] == true
      assert json["data"]["attributes"]["display_value"] == "••••••••"
    end

    test "updates secret value (masks in response)", %{conn: conn, tenant_id: tenant_id} do
      {:ok, secret_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "SECRET_KEY", value: "old-secret", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      params = %{
        "data" => %{
          "type" => "variable",
          "id" => secret_var.id,
          "attributes" => %{
            "value" => "new-secret-value"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{secret_var.id}", params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["display_value"] == "••••••••"
    end

    test "returns 404 for non-existent variable", %{conn: conn, tenant_id: tenant_id} do
      non_existent_id = Ecto.UUID.generate()

      params = %{
        "data" => %{
          "type" => "variable",
          "id" => non_existent_id,
          "attributes" => %{
            "value" => "won't work"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{non_existent_id}", params)

      assert json_response(conn, 404)
    end

    test "cannot update variable from different tenant", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = AlterneraProxy.TestHelpers.create_tenant()

      {:ok, other_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "OTHER", value: "other", is_global: true},
          tenant: other_tenant.id
        )
        |> Ash.create(tenant: other_tenant.id, authorize?: false)

      params = %{
        "data" => %{
          "type" => "variable",
          "id" => other_var.id,
          "attributes" => %{
            "value" => "hacked"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> patch("/api/tenants/#{tenant_id}/variables/#{other_var.id}", params)

      assert json_response(conn, 404)
    end
  end
end
