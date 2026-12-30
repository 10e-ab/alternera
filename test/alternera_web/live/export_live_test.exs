defmodule AlterneraWeb.ExportLiveTest do
  @moduledoc """
  The Export page lists the tenant's pipelines, tests and settings with a
  tick each, and its download (`POST /export/selection`) exports what is
  ticked: the settings sections named, the variables' values unless left
  out.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TenantVarFixtures
  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.ExportImport.Archive
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Schema
  alias Alternera.SettingsCache
  alias Alternera.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    create_variable(tenant.id, "BASE_URL", "https://dev.example")

    pipeline = fn name, host ->
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: host,
          before: [
            %{
              "id" => "set-header",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Base" => "{{BASE_URL}}"}}]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)
    end

    exported_test =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: tenant.id, name: "Exported Test", type: :mock, status_code: 200},
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)

    %{
      tenant: tenant,
      admin: admin,
      one: pipeline.("One", "one.example.com"),
      two: pipeline.("Two", "two.example.com"),
      exported_test: exported_test
    }
  end

  test "?select=pipelines ticks every pipeline and lists what they read", %{conn: conn} = ctx do
    {:ok, view, _html} =
      conn
      |> log_in_user(ctx.admin)
      |> live("/export?select=pipelines&tenant_id=#{ctx.tenant.id}")

    assert has_element?(view, "#export-pipelines-count", "2 of 2 exported")
    assert has_element?(view, "input[name='pipelines[]'][value='#{ctx.one.id}']")
    assert has_element?(view, "#export-variable-BASE_URL", "Name and value")
    refute has_element?(view, "input[name='tests[]']")
    refute has_element?(view, "#export-download[disabled]")
  end

  # Import falls back to the user's stored default tenant, so each Import
  # link names the tenant of the page it is on, as Export does.
  test "the Import links on Export, Pipelines and Tests name the tenant", %{conn: conn} = ctx do
    conn = log_in_user(conn, ctx.admin)
    href = "/import?tenant_id=#{ctx.tenant.id}"

    {:ok, export, _html} = live(conn, "/export?tenant_id=#{ctx.tenant.id}")
    assert has_element?(export, ~s|#export-import-link[href="#{href}"]|)

    {:ok, pipelines, _html} = live(conn, "/pipelines")
    assert has_element?(pipelines, ~s|#pipelines-import-link[href="#{href}"]|)

    {:ok, tests, _html} = live(conn, "/tests")
    assert has_element?(tests, ~s|#tests-import-link[href="#{href}"]|)
  end

  test "the host groups tick their pipelines, and nothing ticked disables Download",
       %{conn: conn} = ctx do
    {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

    assert has_element?(view, "#export-download[disabled]")

    view
    |> element("#export-pipelines input[phx-value-path='host=one.example.com']")
    |> render_click()

    assert has_element?(view, "input[name='pipelines[]'][value='#{ctx.one.id}']")
    refute has_element?(view, "input[name='pipelines[]'][value='#{ctx.two.id}']")

    view |> element("#export-test-#{ctx.exported_test.id}-pick") |> render_click()
    assert has_element?(view, "input[name='tests[]'][value='#{ctx.exported_test.id}']")

    view |> element("#export-variable-values") |> render_click()
    assert has_element?(view, "input[name='variable_values'][value='false']")
  end

  test "the download exports what is ticked", %{conn: conn} = ctx do
    conn =
      conn
      |> log_in_user(ctx.admin)
      |> post("/export/selection", %{
        "tenant_id" => ctx.tenant.id,
        "pipelines" => [ctx.one.id],
        "tests" => [ctx.exported_test.id],
        "settings" => ["recording"],
        "variable_values" => "false"
      })

    {:ok, contents} = Archive.extract_archive(response(conn, 200))

    assert Enum.map(contents.pipelines, & &1["name"]) == ["One"]
    assert Enum.map(contents.tests, & &1["name"]) == ["Exported Test"]

    assert contents.settings |> Map.keys() |> Enum.sort() ==
             ["format_version", "recording", "resource_type"]

    [variable] = contents.meta["requires"]["variables"]
    assert variable["name"] == "BASE_URL"
    refute Map.has_key?(variable, "value")
  end

  test "a ticked schema is listed, posted and exported", %{conn: conn} = ctx do
    {:ok, schema} =
      Schema.create(
        %{tenant_id: ctx.tenant.id, name: "orders/Order", body: %{"type" => "object"}},
        tenant: ctx.tenant.id,
        authorize?: false
      )

    {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

    view |> element("#export-schema-#{schema.id}-pick") |> render_click()
    assert has_element?(view, "input[name='schemas[]'][value='#{schema.id}']")

    conn =
      build_conn()
      |> log_in_user(ctx.admin)
      |> post("/export/selection", %{"tenant_id" => ctx.tenant.id, "schemas" => [schema.id]})

    {:ok, contents} = Archive.extract_archive(response(conn, 200))
    assert [%{"name" => "orders/Order", "source" => "type: object\n"}] = contents.schemas
  end

  test "no settings ticked writes no settings, and values stay by default", %{conn: conn} = ctx do
    conn =
      conn
      |> log_in_user(ctx.admin)
      |> post("/export/selection", %{"tenant_id" => ctx.tenant.id, "pipelines" => [ctx.two.id]})

    {:ok, contents} = Archive.extract_archive(response(conn, 200))

    assert contents.settings == nil
    assert [%{"value" => "https://dev.example"}] = contents.meta["requires"]["variables"]
  end

  describe "requests, systems, people and the other groups" do
    alias Alternera.Intakes.Submissions
    alias Alternera.Intakes.Types
    alias Alternera.Landscape.People
    alias Alternera.Landscape.Systems

    setup ctx do
      fields = [%{"key" => "purpose", "label" => "Purpose", "type" => "long_text"}]

      {:ok, type} =
        Types.create(ctx.tenant.id, ctx.admin, %{key: "request", name: "Request"}, fields)

      {:ok, request} = Submissions.start(ctx.tenant.id, ctx.admin, type.id, "Orders to ERP", %{})
      {:ok, _link} = Submissions.link(request, ctx.admin, :pipeline, ctx.two.id)
      {:ok, erp} = Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, sam} = People.create(ctx.tenant.id, ctx.admin, %{name: "Sam Cole"})
      {:ok, _role} = People.set_part(sam, erp, ctx.admin, :decides)

      %{request: request, erp: erp, sam: sam}
    end

    test "a ticked request is posted, names its type and brings its pipeline",
         %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

      refute has_element?(view, "input[name='requests[]']")
      # A list, so that the pipelines' rows show whatever group they are in.
      render_click(view, "pipeline_view", %{"view" => "list"})
      view |> element("#export-request-#{ctx.request.id}-pick") |> render_click()

      assert has_element?(view, "input[name='requests[]'][value='#{ctx.request.id}']")
      assert has_element?(view, "#export-requests-types", "Request")
      assert has_element?(view, "input[name='pipelines[]'][value='#{ctx.two.id}']")
      assert has_element?(view, "#export-pipeline-#{ctx.two.id}-linked", "Orders to ERP")
      refute has_element?(view, "#export-pipeline-#{ctx.two.id}-called")
      refute has_element?(view, "#export-download[disabled]")

      # The linked pipeline can be unticked, as a called one can.
      view |> element("#export-pipeline-#{ctx.two.id}-pick") |> render_click()
      refute has_element?(view, "input[name='pipelines[]']")

      view |> element("#export-requests-all") |> render_click()
      refute has_element?(view, "input[name='requests[]']")
    end

    test "systems and people are ticked one by one, a part in an unticked system named",
         %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

      view |> element("#export-person-#{ctx.sam.id}-pick") |> render_click()
      assert has_element?(view, "input[name='people[]'][value='#{ctx.sam.id}']")
      assert has_element?(view, "#export-missing-systems", "ERP")
      refute has_element?(view, "#export-download[disabled]")

      view |> element("#export-systems-all") |> render_click()
      assert has_element?(view, "input[name='systems[]'][value='#{ctx.erp.id}']")
      refute has_element?(view, "#export-missing-systems")

      view |> element("#export-system-#{ctx.erp.id}-pick") |> render_click()
      refute has_element?(view, "input[name='systems[]']")

      view |> element("#export-people-all") |> render_click()
      refute has_element?(view, "input[name='people[]']")
      assert has_element?(view, "#export-download[disabled]")
    end

    test "the other groups are ticked one by one or all, and alone enable Download",
         %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

      for group <- ~w(environments variables usage_plans trusted_issuers reverse_sites clients
                      dismissed_hosts request_types other_tasks alerts alert_rules) do
        assert has_element?(view, "#export-group-#{group}-pick")
      end

      refute has_element?(view, "#export-group-systems-pick")
      refute has_element?(view, "input[name='groups[]']")

      view |> element("#export-group-alerts-pick") |> render_click()
      assert has_element?(view, "input[name='groups[]'][value='alerts']")
      refute has_element?(view, "input[name='groups[]'][value='alert_rules']")
      refute has_element?(view, "#export-download[disabled]")

      view |> element("#export-groups-all") |> render_click()
      assert has_element?(view, "input[name='groups[]'][value='environments']")
      assert has_element?(view, "input[name='groups[]'][value='request_types']")

      view |> element("#export-groups-all") |> render_click()
      refute has_element?(view, "input[name='groups[]']")
      assert has_element?(view, "#export-download[disabled]")
    end

    test "?select=everything ticks them all", %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export?select=everything")

      assert has_element?(view, "input[name='requests[]'][value='#{ctx.request.id}']")
      assert has_element?(view, "input[name='systems[]'][value='#{ctx.erp.id}']")
      assert has_element?(view, "input[name='people[]'][value='#{ctx.sam.id}']")
      assert has_element?(view, "input[name='groups[]'][value='alert_rules']")
      assert has_element?(view, "input[name='groups[]'][value='clients']")
    end

    test "a log viewer is sent to Import, which offers no way back", %{conn: conn} = ctx do
      conn = log_in_user(conn, MaskingFixtures.member(ctx.tenant, "log_viewer"))

      assert {:error, {:live_redirect, %{to: "/import", flash: flash}}} = live(conn, "/export")
      assert flash["error"] =~ "needs the developer or tenant admin role"

      {:ok, view, _html} = live(conn, "/import")
      refute has_element?(view, "#import-export-link")
    end

    test "the Trusted issuers group is offered to a tenant admin alone", %{conn: conn} = ctx do
      tester = MaskingFixtures.member(ctx.tenant, "developer")
      {:ok, view, _html} = conn |> log_in_user(tester) |> live("/export")

      assert has_element?(view, "#export-group-usage_plans-pick")
      assert has_element?(view, "#export-group-clients-pick")
      refute has_element?(view, "#export-group-trusted_issuers-pick")
    end
  end

  describe "specs" do
    alias Alternera.Landscape.Systems
    alias Alternera.Specs.Library

    setup ctx do
      tenant = ctx.tenant.id

      {:ok, spec} =
        Library.create(tenant, ctx.admin, %{name: "Sales quotations", features: ["Accepting"]})

      {:ok, _} =
        Library.add_scenario(tenant, ctx.admin, spec.id, %{
          feature: "Accepting",
          text: "An accepted quotation becomes a sales order"
        })

      {:ok, erp} = Systems.create(tenant, ctx.admin, %{key: "erp", name: "ERP"})
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :system, erp.id)
      {:ok, _} = Library.link(tenant, ctx.admin, spec.id, :pipeline, ctx.one.id)

      %{spec: spec, erp: erp}
    end

    test "a spec is ticked one by one or all, posted, and what it links to is named",
         %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export")

      assert has_element?(view, "#export-spec-#{ctx.spec.id}", "Sales quotations")
      assert has_element?(view, "#export-spec-#{ctx.spec.id}", "1 scenario")
      refute has_element?(view, "input[name='specs[]']")
      assert has_element?(view, "#export-download[disabled]")

      view |> element("#export-spec-#{ctx.spec.id}-pick") |> render_click()
      assert has_element?(view, "input[name='specs[]'][value='#{ctx.spec.id}']")
      assert has_element?(view, "#export-summary", "1 spec(s)")
      refute has_element?(view, "#export-download[disabled]")

      # A tick does not bring what the spec links to: the page says so.
      assert has_element?(view, "#export-missing-spec-links", "system ERP")
      assert has_element?(view, "#export-missing-spec-links", "pipeline One")

      view |> element("#export-system-#{ctx.erp.id}-pick") |> render_click()
      render_click(view, "pick_pipeline", %{"id" => ctx.one.id})
      refute has_element?(view, "#export-missing-spec-links")

      view |> element("#export-specs-all") |> render_click()
      refute has_element?(view, "input[name='specs[]']")
    end

    test "?select=everything ticks the specs, and the download carries them",
         %{conn: conn} = ctx do
      {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/export?select=everything")
      assert has_element?(view, "input[name='specs[]'][value='#{ctx.spec.id}']")

      conn =
        build_conn()
        |> log_in_user(ctx.admin)
        |> post("/export/selection", %{"tenant_id" => ctx.tenant.id, "specs" => [ctx.spec.id]})

      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      assert [%{"name" => "Sales quotations", "links" => links, "scenarios" => [_]}] =
               contents.specs

      assert %{"kind" => "system", "key" => "erp", "name" => "ERP"} in links
      # What it links to is not exported with it.
      assert contents.pipelines == []
      assert (contents.tenant_resources[:systems] || []) == []
    end
  end
end
