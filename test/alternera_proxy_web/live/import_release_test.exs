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
        implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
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

    assert has_element?(view, "#import-release-notice", "Moved set")
    refute has_element?(view, "#import-mode-form")

    view |> element("button[phx-click='apply_import']") |> render_click()

    assert has_element?(view, "#import-release-ready")

    assert {:ok, [%{activated_at: nil, name: "Moved set"} | _older]} =
             Releases.list(ctx.target.id, ctx.admin)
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

  test "without release control the page says what to do first", %{conn: conn} = ctx do
    view = upload(conn, ctx)

    assert has_element?(view, "#import-preview-errors", "release control")
  end
end
