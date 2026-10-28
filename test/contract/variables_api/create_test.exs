defmodule AlterneraProxy.Contract.VariablesApi.CreateTest do
  @moduledoc """
  Contract tests for POST /api/tenants/:tenant_id/variables

  Verifies the API contract from specs/015-add-environments-and/contracts/variables-api.yaml
  """
  use AlterneraProxyWeb.ConnCase, async: true

  describe "POST /api/tenants/:tenant_id/variables" do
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

      {:ok, tenant_id: tenant.id, conn: conn}
    end

    test "creates a global variable", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "BASE_URL",
            "value" => "https://api.example.com",
            "description" => "Base API URL",
            "is_global" => true,
            "is_secret" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["key"] == "BASE_URL"
      assert json["data"]["attributes"]["display_value"] == "https://api.example.com"
      assert json["data"]["attributes"]["is_global"] == true
      assert json["data"]["attributes"]["is_secret"] == false
      assert json["data"]["id"]
    end

    test "creates a secret variable", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "API_KEY",
            "value" => "super-secret-key",
            "is_secret" => true,
            "is_global" => true
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["key"] == "API_KEY"
      assert json["data"]["attributes"]["display_value"] == "••••••••"
      assert json["data"]["attributes"]["is_secret"] == true
    end

    test "creates an environment variable", %{conn: conn, tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "ENV_URL",
            "value" => "https://prod.api.example.com",
            "environment_id" => env.id,
            "is_global" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 201)
      assert json["data"]["attributes"]["key"] == "ENV_URL"
      assert json["data"]["attributes"]["is_global"] == false
      assert json["data"]["attributes"]["environment_id"] == env.id
    end

    test "validates required fields", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "description" => "Missing required fields"
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
      assert Enum.any?(json["errors"], &(&1["source"]["pointer"] == "/data/attributes/key"))
    end

    test "validates key format", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "invalid-key-format",
            "value" => "test",
            "is_global" => true
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "validates unique key per tenant (global)", %{conn: conn, tenant_id: tenant_id} do
      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "DUPLICATE", value: "original", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "DUPLICATE",
            "value" => "new",
            "is_global" => true
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "allows same key in different environments", %{conn: conn, tenant_id: tenant_id} do
      {:ok, env1} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Dev"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, env2} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Prod"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "URL", value: "dev.example.com", environment_id: env1.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "URL",
            "value" => "prod.example.com",
            "environment_id" => env2.id,
            "is_global" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json_response(conn, 201)
    end

    test "validates key length", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => String.duplicate("A", 101),
            "value" => "test",
            "is_global" => true
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end

    test "requires environment_id when is_global is false", %{conn: conn, tenant_id: tenant_id} do
      params = %{
        "data" => %{
          "type" => "variable",
          "attributes" => %{
            "tenant_id" => tenant_id,
            "key" => "ENV_VAR",
            "value" => "test",
            "is_global" => false
          }
        }
      }

      conn =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post("/api/tenants/#{tenant_id}/variables", params)

      assert json = json_response(conn, 400)
      assert json["errors"]
    end
  end
end
