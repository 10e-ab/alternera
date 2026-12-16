defmodule AlterneraWeb.ImportAccessTest do
  @moduledoc """
  The import routes took the tenant from the path and never asked whether the
  API key may act in it, while the importer reads and writes that tenant with
  `authorize?: false` — so the preview of any tenant was one request away for
  any key holder, and Apply created tests in it. Both import routes now apply
  the same rule as the export routes.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.ExportImport.Exporter
  alias Alternera.Testing.Test, as: TestResource

  setup %{conn: conn} do
    home = create_tenant()
    other = create_tenant()
    user = create_user(%{current_tenant_id: home.id})
    key = create_api_key(user, home)

    {:ok, _secret} =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: other.id, name: "Other tenant secret", type: :mock, status_code: 200},
        tenant: other.id,
        authorize?: false
      )
      |> Ash.create(tenant: other.id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    document =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "name" => "Other tenant secret",
        "type" => "mock"
      })

    %{conn: conn, home: home, other: other, document: document}
  end

  test "a preview of a tenant the key does not belong to answers 403", %{
    conn: conn,
    other: other,
    document: document
  } do
    conn = post(conn, "/api/tenants/#{other.id}/import/validate", %{"data" => document})

    assert %{"error" => "You do not have access to this tenant"} = json_response(conn, 403)
  end

  test "applying into a tenant the key does not belong to answers 403 and writes nothing", %{
    conn: conn,
    other: other,
    document: document
  } do
    conn = post(conn, "/api/tenants/#{other.id}/import/apply", %{"data" => document})

    assert json_response(conn, 403)

    assert {:ok, tests} = Ash.read(TestResource, authorize?: false, tenant: other.id)
    assert length(tests) == 1
  end

  test "the key's own tenant still previews", %{conn: conn, home: home, document: document} do
    conn = post(conn, "/api/tenants/#{home.id}/import/validate", %{"data" => document})

    assert %{"data" => %{"valid" => true}} = json_response(conn, 200)
  end

  test "a disabled tenant refuses the import", %{conn: conn, home: home, document: document} do
    home
    |> Ash.Changeset.for_update(:update_basic, %{disabled: true}, authorize?: false)
    |> Ash.update!()

    conn = post(conn, "/api/tenants/#{home.id}/import/validate", %{"data" => document})

    assert %{"error" => "This tenant is disabled"} = json_response(conn, 403)
  end

  # A preview with `secrets` says whether a supplied value equals the stored
  # secret, so only a role that may write the variable gets one.
  describe "a preview with secrets" do
    defp key_conn(tenant, role) do
      user = create_user(%{})
      create_membership(user, tenant, role)

      {:ok, key} =
        Alternera.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: user.id,
            tenant_id: tenant.id,
            name: "preview-#{System.unique_integer([:positive])}",
            role: String.to_existing_atom(role),
            expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      build_conn()
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")
    end

    test "is refused for a log viewer", %{home: home, document: document} do
      conn =
        key_conn(home, "log_viewer")
        |> post("/api/tenants/#{home.id}/import/validate", %{
          "data" => document,
          "secrets" => %{"KEY" => "guess"}
        })

      assert %{"error" => "secrets can be supplied" <> _} = json_response(conn, 403)
    end

    # An apply counts a variable whose supplied value equals the stored
    # secret as unchanged: the same oracle as the preview.
    test "an apply with secrets is refused for a log viewer", %{home: home, document: document} do
      conn =
        key_conn(home, "log_viewer")
        |> post("/api/tenants/#{home.id}/import/apply", %{
          "data" => document,
          "secrets" => %{"KEY" => "guess"}
        })

      assert %{"error" => "secrets can be supplied" <> _} = json_response(conn, 403)
    end

    test "is answered for a log viewer without secrets, and for a test admin with",
         %{home: home, document: document} do
      conn =
        key_conn(home, "log_viewer")
        |> post("/api/tenants/#{home.id}/import/validate", %{"data" => document})

      assert conn.status in [200, 422]

      conn =
        key_conn(home, "test_admin")
        |> post("/api/tenants/#{home.id}/import/validate", %{
          "data" => document,
          "secrets" => %{"KEY" => "guess"}
        })

      assert conn.status in [200, 422]
    end
  end
end
