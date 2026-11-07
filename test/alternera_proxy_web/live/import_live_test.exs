defmodule AlterneraProxyWeb.ImportLiveTest do
  @moduledoc """
  Tests for the Import wizard LiveView.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "import-live-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "mount" do
    test "anonymous visit redirects to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: path}}} = live(conn, "/import")
      assert path =~ "/sign-in"
    end

    test "import page mounts at /import", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "Import"
      assert html =~ "Upload"
    end

    test "shows upload step initially", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "Upload YAML or ZIP file"
      assert html =~ "Validate &amp; Preview"
    end

    test "shows step indicator", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/import")

      assert html =~ "1. Upload"
      assert html =~ "2. Preview"
      assert html =~ "3. Results"
    end
  end

  describe "file upload" do
    test "upload form is present", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/import")

      assert has_element?(view, "#import-upload-form")
      assert has_element?(view, "button", "Validate & Preview")
    end
  end

  describe "import mode" do
    test "the preview explains the selected mode", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/import")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Mode Help Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      upload =
        file_input(view, "#import-upload-form", :import_file, [
          %{name: "test.yaml", content: yaml, type: "application/x-yaml"}
        ])

      render_upload(upload, "test.yaml")

      view
      |> element("#import-upload-form")
      |> render_submit()

      # Starts on create-only: matching records are skipped
      assert has_element?(view, "#import-mode-help", "left untouched")

      view
      |> form("#import-mode-form", %{"mode" => "overwrite_all"})
      |> render_change()

      assert has_element?(view, "#import-mode-help", "replaces matching ones")
      assert has_element?(view, "#import-mode-help", "reset to its default or cleared")

      view
      |> form("#import-mode-form", %{"mode" => "update_existing"})
      |> render_change()

      assert has_element?(view, "#import-mode-help", "only the fields the file states")
    end

    # Create only skips what the tenant already has, changed or not; the
    # preview used to call that "Unchanged" and "up to date".
    test "under Create only an existing test is skipped, not called up to date", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      doc = fn status ->
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Skipped Wording Test",
          "type" => "mock",
          "response" => %{"status_code" => status}
        })
      end

      apply_upload(conn, "test.yaml", doc.(200))

      {:ok, view, _html} = live(conn, "/import")

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "test.yaml", content: doc.(201), type: "application/x-yaml"}
      ])
      |> render_upload("test.yaml")

      view |> element("#import-upload-form") |> render_submit()

      assert has_element?(view, "#import-preview-unchanged-label", "Skipped")
      assert has_element?(view, "#import-preview-nothing-to-do", "Nothing to add")
      refute has_element?(view, "#import-preview-nothing-to-do", "up to date")

      view
      |> form("#import-mode-form", %{"mode" => "update_existing"})
      |> render_change()

      assert has_element?(view, "#import-preview-unchanged-label", "Unchanged")
      refute has_element?(view, "#import-preview-nothing-to-do")
    end

    test "a mode the importer does not know is ignored", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/import")

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Unknown Mode Test",
          "type" => "mock"
        })

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "test.yaml", content: yaml, type: "application/x-yaml"}
      ])
      |> render_upload("test.yaml")

      view |> element("#import-upload-form") |> render_submit()

      # "overwrite" names no atom and crashed the page; "ok" does, previewed,
      # and then failed Apply halfway through. Both are sent as a crafted event
      # would send them, bypassing the select's options.
      for mode <- ["overwrite", "ok"] do
        render_change(view, "set_import_mode", %{"mode" => mode})
        assert has_element?(view, "#import-mode-help", "left untouched")
      end

      html = view |> element("button[phx-click='apply_import']") |> render_click()
      assert html =~ "Import Complete"
      assert html =~ "Created: 1"
    end
  end

  describe "results" do
    test "lists a pipeline that failed at apply, and offers no Go to Tests link", %{
      conn: conn,
      tenant: tenant
    } do
      # The tenant's own pipeline declares the context the file's pipeline
      # reads, so the preview is valid. It is gone by Apply, so Apply refuses
      # the reader: the page's route to a pipeline that fails at apply.
      owner =
        Pipeline
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "context owner",
          host_pattern: "owner.example.com",
          context: [%{"name" => "request_id", "type" => "text"}],
          implementation: [%{"id" => "next", "plugin" => "continue"}]
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Context Reader",
          "host_pattern" => "reader.example.com",
          "priority" => 100,
          "enabled" => true,
          "implementation" => [
            %{
              "id" => "answer",
              "plugin" => "respond",
              "settings" => %{"status" => 200, "body" => "${context.request_id}"}
            }
          ]
        })

      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
      {:ok, view, _html} = live(conn, "/import")

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "pipeline.yaml", content: yaml, type: "application/x-yaml"}
      ])
      |> render_upload("pipeline.yaml")

      view |> element("#import-upload-form") |> render_submit()
      refute has_element?(view, "button[phx-click='apply_import'][disabled]")

      Ash.destroy!(owner, authorize?: false, tenant: tenant.id)

      view |> element("button[phx-click='apply_import']") |> render_click()

      assert has_element?(view, "#import-results-pipelines-errors", "Context Reader")
      assert has_element?(view, "#import-results-pipelines-errors", "reads context request_id")
      refute has_element?(view, "#import-results-tests-errors")
      refute has_element?(view, "#import-results-go-to-tests")
      refute has_element?(view, "#import-results-go-to-pipelines")
    end

    test "a pipelines-only import links to Pipelines, not Tests", %{
      conn: conn,
      tenant: tenant
    } do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "pipeline",
          "name" => "Plain Pipeline",
          "host_pattern" => "plain.example.com",
          "priority" => 100,
          "enabled" => true,
          "implementation" => [%{"id" => "next", "plugin" => "continue"}]
        })

      conn = log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin"))
      view = apply_upload(conn, "pipeline.yaml", yaml)

      refute has_element?(view, "#import-results-pipelines-errors")
      assert has_element?(view, "#import-results-go-to-pipelines[href='/pipelines']")
      refute has_element?(view, "#import-results-go-to-tests")
    end

    test "a test written again as it is counts as unchanged, not updated", %{
      conn: conn,
      user: user
    } do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Unchanged Count Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      conn = log_in_user(conn, user)
      apply_upload(conn, "test.yaml", yaml)

      {:ok, view, _html} = live(conn, "/import")

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "test.yaml", content: yaml, type: "application/x-yaml"}
      ])
      |> render_upload("test.yaml")

      view |> element("#import-upload-form") |> render_submit()
      view |> form("#import-mode-form", %{"mode" => "update_existing"}) |> render_change()
      view |> element("button[phx-click='apply_import']") |> render_click()

      assert has_element?(view, "#import-results-tests-unchanged", "Unchanged: 1")
      assert render(view) =~ "Updated: 0"
    end

    test "a file that is not YAML says where, in words", %{conn: conn, user: user} do
      {:ok, view, _html} = live(log_in_user(conn, user), "/import")

      view
      |> file_input("#import-upload-form", :import_file, [
        %{name: "broken.yaml", content: "name: a\n  b: c\n", type: "application/x-yaml"}
      ])
      |> render_upload("broken.yaml")

      view |> element("#import-upload-form") |> render_submit()

      html = render(view)
      assert html =~ "The file is not valid YAML: line 2"
      refute html =~ "ParsingError"
    end

    test "a tests-only import links to Tests, not Pipelines", %{conn: conn, user: user} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Link Target Test",
          "type" => "mock",
          "response" => %{"status_code" => 200}
        })

      view = apply_upload(log_in_user(conn, user), "test.yaml", yaml)

      refute has_element?(view, "#import-results-tests-errors")
      assert has_element?(view, "#import-results-go-to-tests[href='/tests']")
      refute has_element?(view, "#import-results-go-to-pipelines")
    end
  end

  defp apply_upload(conn, name, yaml) do
    {:ok, view, _html} = live(conn, "/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: name, content: yaml, type: "application/x-yaml"}
    ])
    |> render_upload(name)

    view |> element("#import-upload-form") |> render_submit()
    view |> element("button[phx-click='apply_import']") |> render_click()
    assert has_element?(view, "#import-results")
    view
  end
end
