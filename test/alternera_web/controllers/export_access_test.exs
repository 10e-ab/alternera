defmodule AlterneraWeb.ExportAccessTest do
  @moduledoc """
  The export routes read `?tenant_id=` (browser) or the path tenant (API)
  without checking that the caller may act in that tenant, so a denial from
  the resource policies came back as a 500 JSON body — on an HTML route too —
  and a request with no user fell back to the system actor. Both routes now
  apply the tenant page's access rule and refuse without a user.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  setup do
    home = create_tenant()
    other = create_tenant()
    user = create_user(%{current_tenant_id: home.id})
    %{home: home, other: other, user: user}
  end

  test "a browser export of a tenant the user is not in is sent back with a flash", %{
    conn: conn,
    user: user,
    other: other
  } do
    conn = conn |> log_in_user(user) |> get("/export/settings?tenant_id=#{other.id}")

    assert redirected_to(conn) == "/tests"

    assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
             "You do not have access to this tenant"
  end

  test "a browser export of the user's own tenant downloads", %{
    conn: conn,
    user: user,
    home: home
  } do
    conn = conn |> log_in_user(user) |> get("/export/settings?tenant_id=#{home.id}")

    assert conn.status == 200
    assert response_content_type(conn, :"x-yaml") =~ "application/x-yaml"
  end

  test "an API export of a tenant the key's owner is not in answers 403", %{
    conn: conn,
    user: user,
    home: home,
    other: other
  } do
    key = create_api_key(user, home)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> get("/api/tenants/#{other.id}/export")

    assert %{"error" => "You do not have access to this tenant"} = json_response(conn, 403)
  end

  describe "a log viewer" do
    setup ctx do
      viewer = create_user(%{current_tenant_id: ctx.other.id})
      create_membership(viewer, ctx.home, "log_viewer")
      %{viewer: viewer}
    end

    test "downloads nothing from the browser", ctx do
      id = Ash.UUID.generate()
      conn = log_in_user(ctx.conn, ctx.viewer)

      for path <- ~w(all tests pipelines settings) ++ ["tests/#{id}", "pipelines/#{id}"] do
        refused = get(conn, "/export/#{path}?tenant_id=#{ctx.home.id}")
        assert redirected_to(refused) == "/tests"
        assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "needs the developer"
      end

      refused = post(conn, "/export/selection?tenant_id=#{ctx.home.id}", %{"settings" => ["x"]})
      assert redirected_to(refused) == "/tests"
    end

    test "gets nothing over the API, nor does a developer's log_viewer key", ctx do
      developer = create_user()
      create_membership(developer, ctx.home, "developer")
      id = Ash.UUID.generate()

      for user <- [ctx.viewer, developer],
          path <-
            ~w(export tests/export pipelines/export settings/export) ++
              ["systems/#{id}/export", "people/#{id}/export"] do
        key = create_api_key(user, ctx.home, %{role: :log_viewer})

        refused =
          build_conn()
          |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
          |> get("/api/tenants/#{ctx.home.id}/#{path}")

        assert %{"error" => "Exporting needs" <> _} = json_response(refused, 403)
      end
    end
  end

  test "an API export without a key answers 401", %{conn: conn, home: home} do
    conn = get(conn, "/api/tenants/#{home.id}/export")
    assert conn.status == 401
  end
end
