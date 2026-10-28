defmodule AlterneraProxyWeb.FeatureFlagRoutesTest do
  @moduledoc """
  While the Scenarios and Probes flags are off the JSON:API does not
  advertise them: the scenario routes answer 404 and the OpenAPI document
  leaves out their paths and the `probe` test type.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.FeatureFlagRoutes

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{})
    create_membership(user, tenant, "tenant_admin")

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          name: "Flag test key",
          role: :tenant_admin,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("accept", "application/vnd.api+json")

    {:ok, conn: conn, tenant: tenant}
  end

  describe "the scenario routes" do
    test "answer 404 on both mounts with the flag off", %{conn: conn, tenant: tenant} do
      set_feature_flag(:scenarios_enabled, false)

      for prefix <- ["/api/json", "/api"], path <- ["scenarios", "scenario-executions"] do
        conn = get(conn, "#{prefix}/tenants/#{tenant.id}/#{path}")
        assert json_response(conn, 404)["errors"] |> hd() |> Map.fetch!("status") == "404"
      end
    end

    test "are served with the flag on", %{conn: conn, tenant: tenant} do
      set_feature_flag(:scenarios_enabled, true)

      conn = get(conn, "/api/json/tenants/#{tenant.id}/scenarios")
      assert conn.status == 200
    end
  end

  describe "filter_open_api/1" do
    @spec_doc %{
      "paths" => %{
        "/tenants/{tenant_id}/scenarios" => %{},
        "/tenants/{tenant_id}/scenario-executions/{id}" => %{},
        "/tenants/{tenant_id}/tests" => %{}
      },
      "components" => %{
        "schemas" => %{
          "test" => %{"properties" => %{"type" => %{"enum" => ["mock", "spy", "probe"]}}}
        }
      }
    }

    test "drops the scenario paths and the probe type while the flags are off" do
      set_feature_flag(:scenarios_enabled, false)
      set_feature_flag(:probes_enabled, false)

      spec = FeatureFlagRoutes.filter_open_api(@spec_doc)

      assert Map.keys(spec["paths"]) == ["/tenants/{tenant_id}/tests"]
      assert get_in(spec, ~w(components schemas test properties type enum)) == ["mock", "spy"]
    end

    test "keeps everything while the flags are on" do
      set_feature_flag(:scenarios_enabled, true)
      set_feature_flag(:probes_enabled, true)

      assert FeatureFlagRoutes.filter_open_api(@spec_doc) == @spec_doc
    end
  end

  test "the served OpenAPI document leaves the scenario routes out", %{conn: conn} do
    set_feature_flag(:scenarios_enabled, false)

    paths = conn |> get("/api/json/open_api") |> json_response(200) |> Map.fetch!("paths")

    refute Enum.any?(Map.keys(paths), &String.contains?(&1, "/scenario"))
    assert Enum.any?(Map.keys(paths), &String.contains?(&1, "/tests"))
  end
end
