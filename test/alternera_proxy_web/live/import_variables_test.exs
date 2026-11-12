defmodule AlterneraProxyWeb.ImportVariablesTest do
  @moduledoc """
  The Import page's Variables step: the tenant variables a file's pipelines
  need, as forms, before it applies; it can be skipped, and the results say
  what is still missing.
  """

  # async: false — release control is read from SettingsCache by the LiveView
  # process, which only the shared cache reaches.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TenantVarFixtures
  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Testing.Variable

  setup do
    source = create_tenant()
    source_user = create_user(%{current_tenant_id: source.id})
    create_variable(source.id, "BASE_URL", "https://dev.example")
    create_variable(source.id, "API_KEY", "dev-s3cr3t", secret: true)

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: source.id,
        name: "Calls out",
        host_pattern: "moved.example.com",
        before: [
          %{
            "id" => "set-header",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [
                %{
                  "type" => "headers",
                  "set" => %{"X-Base" => "{{BASE_URL}}", "X-Key" => "{{secret.API_KEY}}"}
                }
              ]
            }
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: source.id,
      actor: source_user
    )
    |> Ash.create!(tenant: source.id)

    {:ok, release} = Releases.create(source.id, source_user, name: "Moved set")
    {:ok, map} = Exporter.export_release(release, :unmasked)

    target = create_tenant()
    admin = MaskingFixtures.member(target, "tenant_admin")
    {:ok, _tenant} = Releases.turn_on(target, admin)

    %{yaml: Exporter.to_yaml(map), target: target, admin: admin}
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

  defp variables(tenant_id) do
    Variable
    |> Ash.Query.sort(:key)
    |> Ash.read!(tenant: tenant_id, authorize?: false)
    |> Enum.map(&{&1.key, &1.is_secret})
  end

  test "the forms offer the source's plain value and an empty secret", %{conn: conn} = ctx do
    view = upload(conn, ctx)

    assert has_element?(view, "#import-step-variables")
    view |> element("#import-apply") |> render_click()

    assert has_element?(
             view,
             "#import-variables-form-value-BASE_URL[value='https://dev.example']"
           )

    assert has_element?(view, "#import-variables-form-value-API_KEY[type='password']")
    refute has_element?(view, "#import-variables-form-value-API_KEY[value]")

    view
    |> form("#import-variables-form", %{
      "variables" => %{
        "BASE_URL" => %{"value" => "https://prod.example"},
        "API_KEY" => %{"value" => ""}
      }
    })
    |> render_submit()

    assert has_element?(view, "#import-results-variables", "BASE_URL")
    assert has_element?(view, "#import-results-variables-left", "not ready to activate")
    assert has_element?(view, "#import-results-variables-left", "{{secret.API_KEY}}")
    refute has_element?(view, "#import-release-ready")
    assert variables(ctx.target.id) == [{"BASE_URL", false}]
  end

  test "skipping imports without writing a variable", %{conn: conn} = ctx do
    view = upload(conn, ctx)
    view |> element("#import-apply") |> render_click()
    view |> element("#import-variables-skip") |> render_click()

    refute has_element?(view, "#import-release-ready")
    assert has_element?(view, "#import-results-variables-left", "{{BASE_URL}}")
    assert variables(ctx.target.id) == []
  end
end
