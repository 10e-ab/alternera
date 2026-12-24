defmodule AlterneraWeb.ImportPipelinesNeedTenantAdminTest do
  @moduledoc """
  Importing a pipeline is a pipeline write, which needs the tenant admin or
  developer role. For a log viewer the import page leaves the file's
  pipelines out: the Include row shows Pipelines unticked and disabled,
  ticking it by hand is refused, and Apply writes no pipeline. A tenant
  admin and a developer are unaffected.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.ExportImport.Exporter
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline

  setup do
    # The test env runs at `level: :none`. Other async files raise the same
    # module, so the shared helper keeps the level until the last of them
    # exits; a bare put/delete let one file's on_exit silence another's.
    raise_module_level(AlterneraWeb.PipelineWriteAccess, :warning)

    {:ok, tenant: create_tenant()}
  end

  defp pipeline_yaml do
    Exporter.to_yaml(%{
      "format_version" => 1,
      "resource_type" => "pipeline",
      "name" => "Imported Pipeline",
      "host_pattern" => "imported.example.com",
      "priority" => 100,
      "enabled" => true
    })
  end

  defp preview(conn, tenant, role) do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, role))
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "pipeline.yaml", content: pipeline_yaml(), type: "application/x-yaml"}
    ])
    |> render_upload("pipeline.yaml")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp pipeline_names(tenant) do
    Pipeline
    |> Ash.read!(tenant: tenant.id, authorize?: false)
    |> Enum.map(& &1.name)
  end

  for role <- ["log_viewer"] do
    describe "a #{role}" do
      test "gets the file's pipelines unticked and disabled", %{conn: conn, tenant: tenant} do
        view = preview(conn, tenant, unquote(role))

        assert has_element?(view, "#import-include-pipelines[disabled]")
        refute has_element?(view, "#import-include-pipelines[checked]")
        assert has_element?(view, "#import-pipelines-read-only-note")
      end

      test "is refused when ticking Pipelines by hand", %{conn: conn, tenant: tenant} do
        view = preview(conn, tenant, unquote(role))

        log =
          capture_log(fn ->
            html = render_click(view, "toggle_include", %{"group" => "pipelines"})
            assert html =~ "You don&#39;t have permission to import pipelines"
          end)

        assert log =~ "ImportLive toggle_include refused"
        refute has_element?(view, "#import-include-pipelines[checked]")
      end

      test "applies the import without writing a pipeline", %{conn: conn, tenant: tenant} do
        view = preview(conn, tenant, unquote(role))

        capture_log(fn -> render_click(view, "toggle_include", %{"group" => "pipelines"}) end)
        html = view |> element("button[phx-click='apply_import']") |> render_click()

        assert html =~ "Import Complete"
        assert pipeline_names(tenant) == []
      end
    end
  end

  for role <- ["tenant_admin", "developer"] do
    test "a #{role} imports the file's pipelines", %{conn: conn, tenant: tenant} do
      view = preview(conn, tenant, unquote(role))

      assert has_element?(view, "#import-include-pipelines[checked]")
      refute has_element?(view, "#import-include-pipelines[disabled]")
      refute has_element?(view, "#import-pipelines-read-only-note")

      html = view |> element("button[phx-click='apply_import']") |> render_click()

      assert html =~ "Import Complete"
      assert pipeline_names(tenant) == ["Imported Pipeline"]
    end
  end

  describe "a tenant admin" do
    test "is refused at Apply once demoted, and no pipeline is written", %{
      conn: conn,
      tenant: tenant
    } do
      user = MaskingFixtures.member(tenant, "tenant_admin")
      {:ok, view, _html} = live(log_in_user(conn, user), "/import")

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "pipeline.yaml", content: pipeline_yaml(), type: "application/x-yaml"}
      ])
      |> render_upload("pipeline.yaml")

      view |> element("#import-upload-form") |> render_submit()
      assert has_element?(view, "#import-include-pipelines[checked]")

      MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")

      log =
        capture_log(fn ->
          html = view |> element("button[phx-click='apply_import']") |> render_click()
          assert html =~ "You don&#39;t have permission to import pipelines"
          refute html =~ "Import Complete"
        end)

      assert log =~ "ImportLive apply_import refused"
      assert has_element?(view, "#import-include-pipelines[disabled]")
      assert pipeline_names(tenant) == []
    end
  end
end
