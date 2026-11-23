defmodule AlterneraProxyWeb.ImportReleaseTest do
  @moduledoc """
  A release file on the Import page: no mode to choose, and it lands ready.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Schema

  setup do
    source = create_tenant()
    source_user = create_user(%{current_tenant_id: source.id})

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: source.id,
        name: "Moved",
        host_pattern: "moved.example.com",
        priority: 10,
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: source.id,
      actor: source_user
    )
    |> Ash.create!(tenant: source.id)

    {:ok, release} = Releases.create(source.id, source_user, name: "Moved set")
    {:ok, map} = Exporter.export_release(release, :unmasked)

    target = create_tenant()

    %{
      yaml: Exporter.to_yaml(map),
      target: target,
      admin: MaskingFixtures.member(target, "tenant_admin")
    }
  end

  defp upload(conn, ctx) do
    {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "release-1.yaml", content: ctx.yaml, type: "application/x-yaml"}
    ])
    |> render_upload("release-1.yaml")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  test "it lands ready and says so", %{conn: conn} = ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.target, ctx.admin)

    view = upload(conn, ctx)

    # Named by the file's version (the source's first release, 1.0.0).
    assert has_element?(view, "#import-release-notice", "Release 1.0.0: Moved set")
    refute has_element?(view, "#import-mode-form")
    # The comparison counts against what is live; the tiles, against what
    # is saved, are not shown.
    refute has_element?(view, "#import-preview-tiles")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-release-ready", "Release 1.0.0 is ready")

    assert {:ok, [%{activated_at: nil, name: "Moved set", version: "1.0.0"} | _older]} =
             Releases.list(ctx.target.id, ctx.admin)
  end

  test "the API versions the release uses are listed, one not here marked", %{conn: conn} = ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.target, ctx.admin)

    yaml =
      ctx.yaml
      |> YamlElixir.read_from_string!()
      |> Map.put("api_versions", [%{"api_definition" => "Shop", "version" => "2.0.0"}])
      |> Exporter.to_yaml()

    view = upload(conn, %{ctx | yaml: yaml})

    assert has_element?(view, "#import-release-api-versions", "2.0.0")
    assert has_element?(view, "#import-release-api-version-Shop", "Not here, left out")
  end

  test "Keep this environment's access is sent with the import", %{conn: conn} = ctx do
    {:ok, _tenant} = Releases.turn_on(ctx.target, ctx.admin)

    view = upload(conn, ctx)

    refute has_element?(view, "#import-keep-access-check[checked]")
    view |> element("#import-keep-access-check") |> render_click()
    assert has_element?(view, "#import-keep-access-check[checked]")

    view |> element("button[phx-click='apply_import']") |> render_click()
    assert has_element?(view, "#import-release-ready")
  end

  describe "choosing what to import" do
    test "the file is compared with what is live; leaving all out stops Apply",
         %{conn: conn} = ctx do
      {:ok, _tenant} = Releases.turn_on(ctx.target, ctx.admin)

      view = upload(conn, ctx)

      assert has_element?(view, "#import-release-pick")
      assert has_element?(view, "#import-release-count-added", "1")
      refute has_element?(view, "button[phx-click='apply_import'][disabled]")

      view |> element("#import-release-pick-all") |> render_click()
      assert has_element?(view, "#import-release-left-out", "1 pipeline(s) left out")
      assert has_element?(view, "button[phx-click='apply_import'][disabled]")

      view |> element("#import-release-pick-all") |> render_click()
      refute has_element?(view, "button[phx-click='apply_import'][disabled]")
    end

    test "a ticked change stays as it is live", %{conn: conn} = ctx do
      {:ok, tenant} = Releases.turn_on(ctx.target, ctx.admin)

      live =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Moved",
            host_pattern: "moved.example.com",
            priority: 20,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          tenant: tenant.id,
          authorize?: false
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, first} = Releases.create(tenant.id, ctx.admin)
      {:ok, _active} = Releases.activate(tenant, first.id, ctx.admin)

      view = upload(conn, ctx)
      card = "#import-release-pipeline-#{live.id}"

      assert has_element?(view, "#import-release-count-changed", "1")
      view |> element("#{card}-toggle") |> render_click()
      assert has_element?(view, "#{card}-changes-hint")

      view |> element("#{card}-change-setting-priority") |> render_click()
      assert has_element?(view, "#import-release-left-out", "1 change(s) kept as live")

      view |> element("button[phx-click='apply_import']") |> render_click()
      assert has_element?(view, "#import-release-ready")

      {:ok, saved} = Ash.get(Pipeline, live.id, tenant: tenant.id, authorize?: false)
      assert saved.priority == 20

      assert {:ok, [%{activated_at: nil, selection: selection} | _older]} =
               Releases.list(tenant.id, ctx.admin)

      assert selection == %{to_string(live.id) => saved.revision}
    end
  end

  test "the schemas the release refers to are listed to pick and land with it",
       %{conn: conn} = ctx do
    source = create_tenant()
    source_user = create_user(%{current_tenant_id: source.id})

    {:ok, _schema} =
      Schema.create(%{tenant_id: source.id, name: "orders/Order", body: %{"type" => "object"}},
        authorize?: false,
        tenant: source.id
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: source.id,
        name: "Checks orders",
        host_pattern: "orders.example.com",
        priority: 10,
        before: [
          %{
            "id" => "check",
            "plugin" => "validate",
            "settings" => %{"schema" => %{"$ref" => "registry:orders/Order"}}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: source.id,
      actor: source_user
    )
    |> Ash.create!(tenant: source.id)

    {:ok, release} = Releases.create(source.id, source_user, name: "Orders")
    {:ok, map} = Exporter.export_release(release, :unmasked)
    {:ok, _tenant} = Releases.turn_on(ctx.target, ctx.admin)

    view = upload(conn, %{ctx | yaml: Exporter.to_yaml(map)})

    assert has_element?(view, "#import-schemas-pick", "orders/Order")
    view |> element("button[phx-click='apply_import']") |> render_click()
    assert has_element?(view, "#import-release-ready")

    assert {:ok, [%{name: "orders/Order"}]} =
             Schema.list_for_tenant(ctx.target.id, authorize?: false, tenant: ctx.target.id)
  end

  test "without release control the page says what to do first", %{conn: conn} = ctx do
    view = upload(conn, ctx)

    assert has_element?(view, "#import-preview-errors", "release control")
  end
end
