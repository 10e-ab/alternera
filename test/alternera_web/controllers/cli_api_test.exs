defmodule AlterneraWeb.CliApiTest do
  @moduledoc """
  The endpoints the command-line client needs besides the JSON:API and
  export/import: trading a password for an API key
  (`ApiKeySignInController`), creating tenants and users, managing members
  by email (`AdminApiController`), and creating and deleting clients
  through the JSON:API.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.ApiKey
  alias Alternera.Accounts.Client
  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing
  alias Alternera.Pipelines.ApiDefinition

  defp json_conn(conn), do: put_req_header(conn, "accept", "application/json")

  defp authenticated(conn, key) do
    conn
    |> json_conn()
    |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
  end

  defp super_admin_conn(conn), do: conn |> super_admin_and_conn() |> elem(0)

  defp super_admin_and_conn(conn) do
    Licensing.put_test_override(:pro, true)
    Licensing.put_test_override(:features, %{super_admin_bypass: true})
    user = create_user(%{is_super_admin: true})

    key =
      ApiKey
      |> Ash.Changeset.for_create(:create, %{
        user_id: user.id,
        name: "Installation key",
        role: :super_admin,
        expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
      })
      |> Ash.create!(authorize?: false)

    {authenticated(conn, key), user}
  end

  describe "POST /api/auth/api-keys" do
    setup do
      # Free mode signs in the literal `admin` only; an email needs Pro.
      Licensing.put_test_override(:pro, true)
      tenant = create_tenant()
      user = create_user(%{email: "cli#{System.unique_integer([:positive])}@test.com"})
      create_membership(user, tenant, "tenant_admin")
      %{tenant: tenant, user: user}
    end

    test "a member gets a key of their role in the tenant", %{conn: conn} = ctx do
      body =
        conn
        |> json_conn()
        |> post("/api/auth/api-keys", %{
          email: to_string(ctx.user.email),
          password: "password123",
          tenant_id: ctx.tenant.id
        })
        |> json_response(201)

      assert %{"api_key" => "apikey_" <> _, "role" => "tenant_admin"} = body["data"]

      # The key works.
      conn =
        build_conn()
        |> json_conn()
        |> put_req_header("authorization", "Bearer #{body["data"]["api_key"]}")
        |> get("/api/tenants/#{ctx.tenant.id}/members")

      assert [%{"role" => "tenant_admin"}] = json_response(conn, 200)["data"]
    end

    test "the tenant may be named by its slug", %{conn: conn} = ctx do
      body =
        conn
        |> json_conn()
        |> post("/api/auth/api-keys", %{
          email: to_string(ctx.user.email),
          password: "password123",
          tenant: ctx.tenant.slug
        })
        |> json_response(201)

      assert body["data"]["tenant_id"] == ctx.tenant.id
    end

    test "a slug of 16 characters is not taken for an id", %{conn: conn} = ctx do
      slug = "t" <> String.pad_leading("#{System.unique_integer([:positive])}", 15, "0")
      assert byte_size(slug) == 16
      tenant = create_tenant(%{slug: slug})
      create_membership(ctx.user, tenant, "tenant_admin")

      body =
        conn
        |> json_conn()
        |> post("/api/auth/api-keys", %{
          email: to_string(ctx.user.email),
          password: "password123",
          tenant: slug
        })
        |> json_response(201)

      assert body["data"]["tenant_id"] == tenant.id
    end

    test "a wrong password is a 401 that does not say which", %{conn: conn} = ctx do
      body =
        conn
        |> json_conn()
        |> post("/api/auth/api-keys", %{
          email: to_string(ctx.user.email),
          password: "wrong",
          tenant_id: ctx.tenant.id
        })
        |> json_response(401)

      assert body["error"] == "wrong email or password"
    end

    test "a tenant the user is not in and one that does not exist answer alike",
         %{conn: conn} = ctx do
      other = create_tenant()

      for params <- [%{tenant_id: other.id}, %{tenant: "No such tenant"}] do
        assert %{"error" => "no tenant of yours has that name, slug or id"} =
                 conn
                 |> json_conn()
                 |> post(
                   "/api/auth/api-keys",
                   Map.merge(%{email: to_string(ctx.user.email), password: "password123"}, params)
                 )
                 |> json_response(403)
      end
    end

    test "a name counts only the user's own tenants", %{conn: conn} = ctx do
      # Another tenant's slug is this tenant's name: a name both match.
      shared = "shared-#{System.unique_integer([:positive])}"
      create_tenant(%{slug: shared})

      {:ok, mine} =
        ctx.tenant
        |> Ash.Changeset.for_update(:update_basic, %{name: shared}, authorize?: false)
        |> Ash.update()

      body =
        conn
        |> json_conn()
        |> post("/api/auth/api-keys", %{
          email: to_string(ctx.user.email),
          password: "password123",
          tenant: shared
        })
        |> json_response(201)

      assert body["data"]["tenant_id"] == mine.id
    end

    test "no tenant is refused for anyone but a super admin", %{conn: conn} = ctx do
      conn
      |> json_conn()
      |> post("/api/auth/api-keys", %{email: to_string(ctx.user.email), password: "password123"})
      |> json_response(400)
    end
  end

  describe "admin API" do
    test "a super admin creates a tenant and a user, and adds the user as a member", %{
      conn: conn
    } do
      conn = super_admin_conn(conn)

      tenant =
        conn
        |> post("/api/admin/tenants", %{name: "Created by CLI"})
        |> json_response(201)
        |> Map.fetch!("data")

      assert Ash.get!(Tenant, tenant["id"], authorize?: false).name == "Created by CLI"

      email = "new#{System.unique_integer([:positive])}@test.com"

      conn
      |> post("/api/admin/users", %{email: email, password: "Sup3r-secret-pass", name: "New"})
      |> json_response(201)

      conn
      |> put("/api/tenants/#{tenant["id"]}/members/#{email}", %{role: "developer"})
      |> json_response(201)

      assert [%{"email" => ^email, "role" => "developer"}] =
               conn
               |> get("/api/tenants/#{tenant["id"]}/members")
               |> json_response(200)
               |> Map.fetch!("data")

      conn
      |> put("/api/tenants/#{tenant["id"]}/members/#{email}", %{role: "log_viewer"})
      |> json_response(200)

      assert conn |> delete("/api/tenants/#{tenant["id"]}/members/#{email}") |> response(204)
    end

    test "a super admin lists the accounts, without their secrets", %{conn: conn} do
      conn = super_admin_conn(conn)
      other = create_user(%{name: "Listed"})
      email = to_string(other.email)

      rows = conn |> get("/api/admin/users") |> json_response(200) |> Map.fetch!("data")

      assert %{"name" => "Listed", "super_admin" => false, "disabled" => false} =
               Enum.find(rows, &(&1["email"] == email))

      assert Enum.all?(
               rows,
               &(Map.keys(&1) |> Enum.sort() == ~w(disabled email id name super_admin))
             )
    end

    test "only a super admin's installation key lists accounts", %{conn: conn} do
      tenant = create_tenant()
      admin = create_user()
      create_membership(admin, tenant, "tenant_admin")
      tenant_key = create_api_key(admin, tenant, %{role: :tenant_admin})

      conn |> authenticated(tenant_key) |> get("/api/admin/users") |> json_response(403)

      Licensing.put_test_override(:pro, true)
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      super_admin = create_user(%{is_super_admin: true})
      pinned = create_api_key(super_admin, tenant, %{role: :tenant_admin})

      conn |> authenticated(pinned) |> get("/api/admin/users") |> json_response(403)
    end

    test "a super admin's installation key makes a key for a tenant, by its slug", %{conn: conn} do
      {conn, super_admin} = super_admin_and_conn(conn)
      tenant = create_tenant()

      # A key is only made in a tenant its user is in, a super admin's too.
      assert %{"error" => "no tenant of yours has that name, slug or id"} =
               conn |> post("/api/admin/api-keys", %{tenant: tenant.id}) |> json_response(403)

      create_membership(super_admin, tenant, "tenant_admin")

      body =
        conn
        |> post("/api/admin/api-keys", %{tenant: tenant.slug, name: "setup", expires_in_days: 7})
        |> json_response(201)
        |> Map.fetch!("data")

      assert %{"role" => "tenant_admin", "tenant_id" => tenant_id, "api_key" => plaintext} = body
      assert tenant_id == tenant.id

      # The new key works in its tenant.
      build_conn()
      |> json_conn()
      |> put_req_header("authorization", "Bearer #{plaintext}")
      |> get("/api/tenants/#{tenant.id}/members")
      |> json_response(200)

      # Listed among the caller's keys, without its secret, and nobody else's.
      other = create_user()
      create_membership(other, tenant, "tenant_admin")
      create_api_key(other, tenant, %{role: :tenant_admin, name: "not mine"})

      rows = conn |> get("/api/admin/api-keys") |> json_response(200) |> Map.fetch!("data")
      assert Enum.map(rows, & &1["name"]) == ["Installation key", "setup"]

      assert Enum.all?(
               rows,
               &(Map.keys(&1) |> Enum.sort() == ~w(disabled expires_at id name role tenant_id))
             )
    end

    test "a super admin's key has their membership's role, and names count their tenants only",
         %{conn: conn} do
      {conn, super_admin} = super_admin_and_conn(conn)
      # One tenant's name is another's slug: both match the reference.
      n = System.unique_integer([:positive])
      name = "shared-#{n}"
      mine = create_tenant(%{name: name, slug: "mine-#{n}"})
      _theirs = create_tenant(%{name: "Other #{n}", slug: name})
      create_membership(super_admin, mine, "developer")

      assert %{"role" => "developer", "tenant_id" => tenant_id} =
               conn
               |> post("/api/admin/api-keys", %{tenant: name})
               |> json_response(201)
               |> Map.fetch!("data")

      assert tenant_id == mine.id
    end

    test "a key for a tenant names one, and a tenant's key may not make another",
         %{conn: conn} do
      super_admin = super_admin_conn(conn)

      assert %{"error" => "name the tenant the key is for (tenant)"} =
               super_admin |> post("/api/admin/api-keys", %{}) |> json_response(400)

      tenant = create_tenant()
      admin = create_user()
      create_membership(admin, tenant, "tenant_admin")
      tenant_key = create_api_key(admin, tenant, %{role: :tenant_admin})

      conn
      |> authenticated(tenant_key)
      |> post("/api/admin/api-keys", %{tenant: tenant.id})
      |> json_response(403)
    end

    test "a super admin's key for one tenant may not create tenants or users", %{conn: conn} do
      Licensing.put_test_override(:pro, true)
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      tenant = create_tenant()
      user = create_user(%{is_super_admin: true})
      key = create_api_key(user, tenant, %{role: :tenant_admin})
      conn = authenticated(conn, key)

      conn |> post("/api/admin/tenants", %{name: "Not allowed"}) |> json_response(403)

      conn
      |> post("/api/admin/users", %{
        email: "nope#{System.unique_integer([:positive])}@test.com",
        password: "Sup3r-secret-pass"
      })
      |> json_response(403)
    end

    test "a log viewer learns nothing about an email", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "log_viewer")
      key = create_api_key(user, tenant, %{role: :log_viewer})
      other = create_user()
      conn = authenticated(conn, key)

      known =
        conn
        |> put("/api/tenants/#{tenant.id}/members/#{other.email}", %{role: "log_viewer"})

      unknown =
        conn
        |> put("/api/tenants/#{tenant.id}/members/nobody-#{System.unique_integer()}@test.com", %{
          role: "log_viewer"
        })

      assert known.status == 403
      assert {unknown.status, unknown.resp_body} == {known.status, known.resp_body}
    end

    test "a tenant admin's log viewer key may not manage members", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :log_viewer})

      conn
      |> authenticated(key)
      |> put("/api/tenants/#{tenant.id}/members/#{create_user().email}", %{role: "log_viewer"})
      |> json_response(403)
    end

    test "a tenant admin may not create a tenant", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :tenant_admin})

      conn
      |> authenticated(key)
      |> post("/api/admin/tenants", %{name: "Not allowed"})
      |> json_response(403)
    end

    test "a member's email matches with spaces trimmed and in any case", %{conn: conn} do
      conn = super_admin_conn(conn)
      tenant = create_tenant()
      user = create_user()

      conn
      |> put(
        "/api/tenants/#{tenant.id}/members/#{URI.encode(" " <> String.upcase(to_string(user.email)) <> " ")}",
        %{role: "log_viewer"}
      )
      |> json_response(201)
    end

    test "a created user's email is trimmed, as the member endpoints trim it", %{conn: conn} do
      conn = super_admin_conn(conn)
      email = "trim#{System.unique_integer([:positive])}@test.com"

      assert %{"data" => %{"email" => ^email}} =
               conn
               |> post("/api/admin/users", %{email: "  #{email} ", password: "Sup3r-secret-pass"})
               |> json_response(201)
    end

    test "a tenant admin cannot remove themselves", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :tenant_admin})

      assert %{"error" => "you cannot remove yourself from the tenant"} =
               conn
               |> authenticated(key)
               |> delete("/api/tenants/#{tenant.id}/members/#{user.email}")
               |> json_response(403)
    end

    test "a tenant admin cannot change their own role", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :tenant_admin})

      response =
        conn
        |> authenticated(key)
        |> put("/api/tenants/#{tenant.id}/members/#{user.email}", %{role: "log_viewer"})

      assert response.status in [400, 403, 422]
      assert response.resp_body =~ "You cannot change your own role"
    end

    test "an unknown role or email is refused", %{conn: conn} do
      conn = super_admin_conn(conn)
      tenant = create_tenant()

      conn
      |> put("/api/tenants/#{tenant.id}/members/nobody@test.com", %{role: "log_viewer"})
      |> json_response(404)

      conn
      |> put("/api/tenants/#{tenant.id}/members/nobody@test.com", %{role: "owner"})
      |> json_response(400)
    end
  end

  describe "clients through the JSON:API" do
    test "a tenant admin creates and deletes one", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :tenant_admin})

      conn =
        conn
        |> authenticated(key)
        |> put_req_header("content-type", "application/vnd.api+json")

      body =
        conn
        |> post("/api/json/tenants/#{tenant.id}/clients", %{
          data: %{
            type: "client",
            attributes: %{
              tenant_id: tenant.id,
              display_name: "ci-runner",
              auth_methods: ["password"],
              auth_match: "any",
              active: true
            }
          }
        })
        |> json_response(201)

      id = body["data"]["id"]
      assert is_binary(body["meta"]["plaintext_password"])

      assert Ash.get!(Client, id, tenant: tenant.id, authorize?: false).display_name ==
               "ci-runner"

      assert conn |> delete("/api/json/tenants/#{tenant.id}/clients/#{id}") |> response(200)
    end
  end

  describe "API definitions through the JSON:API" do
    test "a member lists them, read only", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "tenant_admin")
      key = create_api_key(user, tenant, %{role: :tenant_admin})

      {:ok, _} =
        ApiDefinition.create(
          %{
            tenant_id: tenant.id,
            name: "Orders",
            namespace: "orders",
            document: %{"openapi" => "3.1.0", "info" => %{"title" => "Orders", "version" => "1"}}
          },
          tenant: tenant.id,
          authorize?: false
        )

      body =
        conn
        |> authenticated(key)
        |> get("/api/json/tenants/#{tenant.id}/api-definitions")
        |> json_response(200)

      assert [%{"attributes" => %{"name" => "Orders"}}] = body["data"]
    end

    test "the OpenAPI document still builds", %{conn: conn} do
      body = conn |> json_conn() |> get("/api/json/open_api") |> json_response(200)
      assert Map.has_key?(body["paths"], "/tenants/{tenant_id}/api-definitions")
    end
  end

  describe "GET /api/system/health" do
    test "says the install's version, which the client compares with its own", %{conn: conn} do
      tenant = create_tenant()
      user = create_user()
      create_membership(user, tenant, "log_viewer")
      key = create_api_key(user, tenant, %{role: :log_viewer})

      body = conn |> authenticated(key) |> get("/api/system/health") |> json_response(200)

      assert body["status"] == "ok"
      assert body["version"] == to_string(Application.spec(:alternera, :vsn))
    end
  end
end
