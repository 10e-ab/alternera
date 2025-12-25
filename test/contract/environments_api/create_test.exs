defmodule ReactiveProxy.Contract.EnvironmentsApi.CreateTest do
  @moduledoc """
  Contract tests for POST /api/tenants/:tenant_id/environments

  Verifies the API contract from specs/015-add-environments-and/contracts/environments-api.yaml
  """
  use ReactiveProxyWeb.ConnCase, async: true

  describe "POST /api/tenants/:tenant_id/environments" do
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

      {:ok, tenant_id: tenant.id, conn: conn}
    end

    test "creates a new environment", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Production",
            "description" => "Production environment",
            "color" => "#EF4444"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["name"] == "Production"
      assert json["data"]["attributes"]["description"] == "Production environment"
      assert json["data"]["attributes"]["color"] == "#EF4444"
      # First environment created is automatically set as active
      assert json["data"]["attributes"]["is_active"] == true
      assert json["data"]["id"]
    end

    test "validates required fields", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "description" => "Missing name"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/name"))
    end

    test "validates unique name per tenant", %{conn: conn, tenant_id: tenant_id} do
      {:ok, _env} =
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Development"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id)

      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Development"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "allows same name in different tenants", %{conn: conn, tenant_id: tenant_id} do
      other_tenant = ReactiveProxy.TestHelpers.create_tenant()

      {:ok, _env} =
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Development"}, tenant: other_tenant.id)
        |> Ash.create(tenant: other_tenant.id)

      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Development"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json_response(conn, 201)
    end

    test "validates name length", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => String.duplicate("a", 101)
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "validates color format", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "Test",
            "color" => "invalid-color"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "first environment created is set as active", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "environment",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "name" => "First Environment"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/environments", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["is_active"] == true
    end
  end
end
