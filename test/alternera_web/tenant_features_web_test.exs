defmodule AlterneraWeb.TenantFeaturesWebTest do
  @moduledoc """
  What a tenant's switched-off feature (`Alternera.TenantFeatures`) closes:
  its pages and header entry, its API routes and its MCP tools; and that
  every page, route and tool is mapped or known to belong to none.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import AlterneraWeb.McpRpc
  import Phoenix.LiveViewTest

  alias Alternera.Intakes.{Intake, Types}
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias AlterneraWeb.FeatureSurfaces

  # Of no feature: what the installation, the clients and the recording need.
  @no_feature_segments ~w(admin-status async auth-profiles basic connection-quota masking
    monitor pool protocol rate-limits recording retention reverse-proxy storage storage-limits testing certificate-errors certificates
    client-api-keys client-jwt-subjects client-usage clients environments export http-exchanges
    import inbound-connections members memberships metrics notifications outbound-connections
    passthrough-stats proxy-client-certificates reverse-sites saved-searches server-certificates
    settings store token-signing-keys tree-views triggers trusted-issuers trusted-roots
    upstream-ca-certificates upstream-client-certificates usage-plans variables versions
    websocket-messages websocket-sessions)

  @no_feature_modules [
    Alternera.Mcp.AdminTools,
    Alternera.Mcp.AssistantTools,
    Alternera.Mcp.CertificateTools,
    Alternera.Mcp.MetricsTools,
    Alternera.Mcp.ObservabilityTools,
    Alternera.Mcp.ProxyTools,
    Alternera.Mcp.ReverseProxyTools,
    Alternera.Mcp.SavedSearchTools,
    Alternera.Mcp.SessionTools,
    Alternera.Mcp.SettingsTools,
    Alternera.Mcp.TrustStoreTools,
    Alternera.Mcp.UsagePlanTools,
    Alternera.Mcp.UserGuideTools,
    Alternera.Mcp.VersionTools
  ]

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    key = create_api_key(user, tenant, %{role: :developer})

    api =
      conn
      |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
      |> put_req_header("content-type", "application/json")

    %{conn: log_in_user(conn, user), api: api, tenant: tenant, user: user}
  end

  defp off(tenant, id), do: {:ok, _} = TenantFeatures.put(tenant, id, false, SystemActor.new())

  describe "pages" do
    test "an off feature's page says so, with the way to turn it on", ctx do
      off(ctx.tenant, :specs)

      assert {:error, {_kind, %{to: "/turned-off/specs"}}} = live(ctx.conn, "/specs")

      {:ok, view, _html} = live(ctx.conn, "/turned-off/specs")
      assert has_element?(view, "#feature-turned-off h2", "Specs is turned off for")
      assert has_element?(view, "#feature-turned-off-settings[href*='tenants_tab=features']")
      refute has_element?(view, "#main-nav-links a[href^='/specs']")
      assert has_element?(view, "#main-nav-links a[href^='/systems']")
    end

    test "a member who is no admin gets no link to Features", ctx do
      off(ctx.tenant, :specs)
      member = create_user()
      create_membership(member, ctx.tenant, "developer")

      {:ok, view, _html} =
        live(
          log_in_user(build_conn(), member),
          "/turned-off/specs?tenant_id=#{ctx.tenant.id}"
        )

      assert has_element?(view, "#feature-turned-off")
      refute has_element?(view, "#feature-turned-off-settings")
    end

    test "the page of a feature that is on goes to it", ctx do
      assert {:error, {_kind, %{to: "/work"}}} = live(ctx.conn, "/turned-off/requests")
    end

    test "a page with the Workbench beside it is served, on and off", ctx do
      assert html_response(get(ctx.conn, "/specs"), 200) =~ ~s(id="workbench)

      off(ctx.tenant, :specs)
      assert html_response(get(ctx.conn, "/turned-off/specs"), 200)
    end

    test "an open page follows a switch", ctx do
      {:ok, specs, _html} = live(ctx.conn, "/specs")
      assert has_element?(specs, "#main-nav-links a[href^='/tests']")

      off(ctx.tenant, :tests)
      # The page looks 300 ms after the switch.
      Process.sleep(500)
      refute has_element?(specs, "#main-nav-links a[href^='/tests']")

      off(ctx.tenant, :specs)
      assert_redirect(specs, "/turned-off/specs", 1_000)
    end

    test "the turned-off page goes to the feature when it is on again", ctx do
      off(ctx.tenant, :specs)
      {:ok, view, _html} = live(ctx.conn, "/turned-off/specs?tenant_id=#{ctx.tenant.id}")
      {:ok, _} = TenantFeatures.put(ctx.tenant, :specs, true, SystemActor.new())
      assert_redirect(view, "/specs?tenant_id=#{ctx.tenant.id}", 1_000)
    end

    test "Releases closes its tab of the Pipelines page alone", ctx do
      off(ctx.tenant, :releases)

      assert {:error, {_kind, %{to: "/turned-off/releases"}}} =
               live(ctx.conn, "/pipelines?pipelines_tab=releases")

      assert {:ok, _view, _html} = live(ctx.conn, "/pipelines")
      {:ok, view, _html} = live(ctx.conn, "/turned-off/releases")
      assert has_element?(view, "#feature-turned-off h2", "Releases is turned off for")

      {:ok, _} = TenantFeatures.put(ctx.tenant, :releases, true, SystemActor.new())
      assert_redirect(view, "/pipelines?pipelines_tab=releases", 1_000)
    end

    test "another tenant in the same browser is not affected", ctx do
      other = create_tenant()
      create_membership(ctx.user, other, "tenant_admin")
      off(ctx.tenant, :specs)
      assert {:ok, _view, _html} = live(ctx.conn, "/specs?tenant_id=#{other.id}")

      to = "/turned-off/specs?tenant_id=#{ctx.tenant.id}"

      assert {:error, {_kind, %{to: ^to}}} =
               live(ctx.conn, "/specs?tenant_id=#{ctx.tenant.id}")
    end
  end

  describe "downloads" do
    test "an off feature's are refused, saying why", ctx do
      id = Ash.UUID.generate()

      downloads = [
        requests: "/requests/#{id}/markdown",
        resources: "/resources/currencies/export.csv",
        tests: "/tests/#{id}/response-body",
        tests: "/export/tests",
        pipelines: "/export/pipelines"
      ]

      for {feature, path} <- downloads do
        refute get(ctx.conn, path).resp_body =~ "is turned off"
        off(ctx.tenant, feature)
        name = TenantFeatures.get(feature).name
        assert response(get(ctx.conn, path), 404) == "#{name} is turned off for this tenant."
        {:ok, _} = TenantFeatures.put(ctx.tenant, feature, true, SystemActor.new())
      end
    end

    test "the tenant is the address's, and a document needs both its features off", ctx do
      other = create_tenant()
      create_membership(ctx.user, other, "tenant_admin")
      off(ctx.tenant, :pipelines)
      assert get(ctx.conn, "/export/pipelines?tenant_id=#{other.id}").status == 200

      upper = String.upcase(ctx.tenant.id)
      assert get(ctx.conn, "/export/pipelines?tenant_id=#{upper}").status == 404

      document = "/documents/#{Ash.UUID.generate()}/download"
      off(ctx.tenant, :requests)
      assert response(get(ctx.conn, document), 404) == "No such file."
      off(ctx.tenant, :systems)
      assert response(get(ctx.conn, document), 404) =~ "is turned off"
    end
  end

  # The plug reads the switches of the tenant the address names; that the
  # user may read that tenant is each controller's check.
  describe "downloads of a tenant the user is no member of" do
    setup ctx do
      other = create_tenant()
      admin = create_user(%{current_tenant_id: other.id})

      {:ok, types} = Types.list(other.id, admin)

      {:ok, request} =
        Ash.create(
          Intake,
          %{intake_type_id: hd(types).id, title: "Hidden from strangers"},
          action: :start,
          actor: admin,
          tenant: other.id
        )

      Map.merge(ctx, %{other: other, admin: admin, request: request})
    end

    test "are refused, whatever the user's own tenant has on", ctx do
      paths = [
        "/requests/#{ctx.request.id}/markdown",
        "/export/tests",
        "/export/pipelines",
        "/export/tests/#{Ash.UUID.generate()}",
        "/resources/currencies/export.csv",
        "/export/all",
        "/export/settings"
      ]

      for path <- paths do
        conn = get(ctx.conn, path <> "?tenant_id=#{ctx.other.id}")
        # The exports send them back to /tests, the others say not found.
        assert conn.status in [302, 404], "#{path}: #{conn.status}"
        refute conn.resp_body =~ "Hidden from strangers"
        assert get_resp_header(conn, "content-disposition") == []
      end

      # The request is there for one who may read it.
      conn = get(log_in_user(build_conn(), ctx.admin), "/requests/#{ctx.request.id}/markdown")
      assert response(conn, 200) =~ "Hidden from strangers"
    end
  end

  test "an address written differently is the same page or download", ctx do
    other = create_tenant()
    create_membership(ctx.user, other, "tenant_admin")
    off(other, :pipelines)

    for path <- [
          "/export/pipelines?tenant_id=%20#{other.id}",
          "/export/p%69pelines?tenant_id=#{other.id}"
        ] do
      assert response(get(ctx.conn, path), 404) == "Pipelines is turned off for this tenant."
    end

    off(ctx.tenant, :specs)
    assert {:error, {_kind, %{to: "/turned-off/specs"}}} = live(ctx.conn, "/sp%65cs")
  end

  describe "the API" do
    test "an off feature's routes answer 404 and say why", ctx do
      path = "/tenants/#{ctx.tenant.id}/specs"

      api =
        ctx.api
        |> delete_req_header("content-type")
        |> put_req_header("accept", "application/vnd.api+json")

      assert get(api, "/api/json" <> path).status == 200

      off(ctx.tenant, :specs)

      for prefix <- ["/api/json", "/api"] do
        assert %{"errors" => [%{"detail" => "Specs is turned off for this tenant"}]} =
                 json_response(get(api, prefix <> path), 404)
      end

      # Written differently, the router takes them, and so does the gate.
      for path <- [
            "/tenants/#{String.upcase(ctx.tenant.id)}/specs",
            "//tenants/#{ctx.tenant.id}//specs"
          ] do
        assert get(api, "/api/json" <> path).status == 404
      end

      assert get(api, "/api/json/tenants/#{ctx.tenant.id}/systems").status == 200
    end

    test "a tenant's releases go with Releases, and with Pipelines", ctx do
      path = "/api/json/tenants/#{ctx.tenant.id}/pipeline-releases"

      api =
        ctx.api
        |> delete_req_header("content-type")
        |> put_req_header("accept", "application/vnd.api+json")

      assert get(api, path).status == 200

      for id <- [:releases, :pipelines] do
        off(ctx.tenant, id)
        assert get(api, path).status == 404
        {:ok, _} = TenantFeatures.put(ctx.tenant, id, true, SystemActor.new())
      end

      off(ctx.tenant, :releases)
      assert get(api, "/api/json/tenants/#{ctx.tenant.id}/pipelines").status == 200
    end

    test "every route under a tenant is a feature's or known to be none's" do
      segments =
        for domain <- AlterneraWeb.AshJsonApiRouter.domains(),
            resource <- Ash.Domain.Info.resources(domain),
            AshJsonApi.Resource in Spark.extensions(resource),
            route <- AshJsonApi.Resource.Info.routes(resource),
            ["tenants", _id, segment | _] <- [String.split(route.route, "/", trim: true)],
            uniq: true,
            do: segment

      assert length(segments) > 50
      assert segments -- (FeatureSurfaces.segments() ++ @no_feature_segments) == []
    end
  end

  describe "the MCP tools" do
    test "an off feature's tools are not listed, and a call says why", ctx do
      api = put_req_header(ctx.api, "accept", "application/json, text/event-stream")
      names = fn -> rpc(api, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"]) end

      assert "list_specs" in names.()
      off(ctx.tenant, :specs)
      off(ctx.tenant, :pipelines)
      listed = names.()
      refute "list_specs" in listed
      refute "list_pipelines" in listed
      assert "list_environments" in listed
      assert "list_systems" in listed
      # Tests is still on.
      assert "join_editing_session" in listed

      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               rpc(api, "tools/call", %{name: "list_specs", arguments: %{input: %{}}})

      assert text =~ "turned off for this tenant"
    end

    test "Releases takes its tools and leaves the pipelines'", ctx do
      api = put_req_header(ctx.api, "accept", "application/json, text/event-stream")
      names = fn -> rpc(api, "tools/list", %{})["result"]["tools"] |> Enum.map(& &1["name"]) end
      tools = ["list_pipeline_releases", "export_pipeline_release"]

      assert tools -- names.() == []
      off(ctx.tenant, :releases)
      listed = names.()
      assert tools -- listed == tools
      assert "list_pipelines" in listed
    end

    test "every tool's module is a feature's or known to be none's" do
      unmapped =
        for tool <- AshAi.Info.tools(Alternera.Mcp),
            FeatureSurfaces.tool_features(tool) == [],
            tool.name not in [:list_environments, :format_yaml],
            tool.resource not in @no_feature_modules,
            do: tool.name

      assert unmapped == []
    end
  end

  test "every Workbench tab named here is one the Workbench has" do
    types =
      for {_app, _, _} = app <- Application.loaded_applications(),
          elem(app, 0) == :alternera,
          {:ok, modules} = :application.get_key(:alternera, :modules),
          module <- modules,
          String.starts_with?(inspect(module), "AlterneraWeb.Workbench."),
          Code.ensure_loaded?(module) and function_exported?(module, :type, 0),
          do: module.type()

    assert FeatureSurfaces.tabs() -- types == []

    # A new tab type is a feature's, or one of these.
    assert (types -- FeatureSurfaces.tabs()) --
             ~w(client exchange replay reverse-site search trace) == []
  end
end
