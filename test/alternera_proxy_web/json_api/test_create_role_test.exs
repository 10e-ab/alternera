defmodule AlterneraProxyWeb.JsonApi.TestCreateRoleTest do
  @moduledoc """
  Role matrix for `POST /api/tenants/:tenant_id/tests` and
  `POST /api/tenants/:tenant_id/tests/from-exchange` through the real router,
  with a real API key — `AlterneraProxy.Testing.Test`'s create policy now
  requires `tenant_admin` or `test_admin` (see `TestCreatePolicyTest` for the
  resource-level coverage; this file is the JSON:API surface, mirroring
  `ApiKeyRoleFloorTest`'s pattern of a real bearer key through the router).
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    {:ok, conn: conn, tenant: tenant}
  end

  defp bearer(conn, plaintext_key) do
    conn
    |> put_req_header("authorization", "Bearer #{plaintext_key}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp member_with_key(tenant, membership_role, key_role) do
    user = TestHelpers.create_user(%{})
    membership = TestHelpers.create_membership(user, tenant, membership_role)

    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          name: "test-create-role-#{System.unique_integer([:positive])}",
          role: key_role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    %{user: user, membership: membership, plaintext_key: api_key.__metadata__[:plaintext_api_key]}
  end

  defp create_test_params(tenant_id) do
    %{
      "data" => %{
        "type" => "test",
        "attributes" => %{
          "tenant_id" => tenant_id,
          "name" => "Role matrix mock #{System.unique_integer([:positive])}",
          "type" => "mock",
          "status_code" => 200
        }
      }
    }
  end

  defp create_exchange!(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://api.example.com/users/1",
      status_code: 200,
      request_headers: %{"host" => "api.example.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_from_exchange_params(exchange_id) do
    %{
      "data" => %{
        "type" => "test",
        "attributes" => %{
          "exchange_id" => exchange_id,
          "type" => "mock"
        }
      }
    }
  end

  describe "POST /api/tenants/:tenant_id/tests" do
    test "log_viewer key is refused", %{conn: conn, tenant: tenant} do
      %{plaintext_key: key} = member_with_key(tenant, "log_viewer", :log_viewer)

      conn =
        conn
        |> bearer(key)
        |> post("/api/tenants/#{tenant.id}/tests", create_test_params(tenant.id))

      assert json_response(conn, 403)
    end

    test "test_admin key is allowed", %{conn: conn, tenant: tenant} do
      %{plaintext_key: key} = member_with_key(tenant, "test_admin", :test_admin)

      conn =
        conn
        |> bearer(key)
        |> post("/api/tenants/#{tenant.id}/tests", create_test_params(tenant.id))

      assert json_response(conn, 201)
    end

    test "tenant_admin key is allowed", %{conn: conn, tenant: tenant} do
      %{plaintext_key: key} = member_with_key(tenant, "tenant_admin", :tenant_admin)

      conn =
        conn
        |> bearer(key)
        |> post("/api/tenants/#{tenant.id}/tests", create_test_params(tenant.id))

      assert json_response(conn, 201)
    end

    test "a key whose role is lower than its owner's membership is refused", %{
      conn: conn,
      tenant: tenant
    } do
      %{plaintext_key: key} = member_with_key(tenant, "tenant_admin", :log_viewer)

      conn =
        conn
        |> bearer(key)
        |> post("/api/tenants/#{tenant.id}/tests", create_test_params(tenant.id))

      assert json_response(conn, 403)
    end

    test "a key whose role exceeds its owner's current membership is refused", %{
      conn: conn,
      tenant: tenant
    } do
      %{membership: membership, plaintext_key: key} =
        member_with_key(tenant, "test_admin", :test_admin)

      membership
      |> Ash.Changeset.for_update(:update, %{role: :log_viewer})
      |> Ash.update!(authorize?: false)

      conn =
        conn
        |> bearer(key)
        |> post("/api/tenants/#{tenant.id}/tests", create_test_params(tenant.id))

      assert json_response(conn, 403)
    end
  end

  describe "POST /api/tenants/:tenant_id/tests/from-exchange" do
    test "log_viewer key is refused", %{conn: conn, tenant: tenant} do
      exchange = create_exchange!(tenant)
      %{plaintext_key: key} = member_with_key(tenant, "log_viewer", :log_viewer)

      conn =
        conn
        |> bearer(key)
        |> post(
          "/api/tenants/#{tenant.id}/tests/from-exchange",
          create_from_exchange_params(exchange.id)
        )

      assert json_response(conn, 403)
    end

    test "test_admin key is allowed", %{conn: conn, tenant: tenant} do
      exchange = create_exchange!(tenant)
      %{plaintext_key: key} = member_with_key(tenant, "test_admin", :test_admin)

      conn =
        conn
        |> bearer(key)
        |> post(
          "/api/tenants/#{tenant.id}/tests/from-exchange",
          create_from_exchange_params(exchange.id)
        )

      assert json_response(conn, 201)
    end

    test "tenant_admin key is allowed", %{conn: conn, tenant: tenant} do
      exchange = create_exchange!(tenant)
      %{plaintext_key: key} = member_with_key(tenant, "tenant_admin", :tenant_admin)

      conn =
        conn
        |> bearer(key)
        |> post(
          "/api/tenants/#{tenant.id}/tests/from-exchange",
          create_from_exchange_params(exchange.id)
        )

      assert json_response(conn, 201)
    end
  end
end
