defmodule AlterneraProxyWeb.ExportLiveTest do
  @moduledoc """
  The Export page lists the tenant's pipelines, tests and settings with a
  tick each, and its download (`POST /export/selection`) exports what is
  ticked: the settings sections named, the variables' values unless left
  out.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Schema
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource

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
end
