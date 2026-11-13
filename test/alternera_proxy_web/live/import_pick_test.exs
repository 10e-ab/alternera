defmodule AlterneraProxyWeb.ImportPickTest do
  @moduledoc """
  Choosing what of a plain file to import on the Import page: its
  pipelines compared with what is saved here under the mode, a tick per
  test, and the settings block by section and field (the assistant's
  switches item by item). Tick means "leave
  out", as it does for a release.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.Test, as: TestResource

  setup do
    tenant = create_tenant()
    %{tenant: tenant, admin: MaskingFixtures.member(tenant, "tenant_admin")}
  end

  defp upload(conn, ctx, yaml) do
    {:ok, view, _html} = conn |> log_in_user(ctx.admin) |> live("/import")

    view
    |> file_input("#import-upload-form", :import_file, [
      %{name: "import.yaml", content: yaml, type: "application/x-yaml"}
    ])
    |> render_upload("import.yaml")

    view |> element("#import-upload-form") |> render_submit()
    view
  end

  defp mode(view, mode),
    do: view |> element("#import-mode-form") |> render_change(%{"mode" => mode})

  defp apply_import(view),
    do: view |> element("button[phx-click='apply_import']") |> render_click()

  describe "pipelines" do
    setup ctx do
      saved =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: ctx.tenant.id,
            name: "Moved",
            host_pattern: "moved.example.com",
            priority: 20,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          tenant: ctx.tenant.id,
          authorize?: false
        )
        |> Ash.create!(tenant: ctx.tenant.id)

      yaml =
        saved
        |> Exporter.export_pipeline()
        |> Map.merge(%{"priority" => 5, "description" => "From the file"})
        |> Exporter.to_yaml()

      %{saved: saved, yaml: yaml, card: "#import-pipelines-pipeline-#{saved.id}"}
    end

    test "Create only shows nothing to pick of a pipeline the tenant has", %{conn: conn} = ctx do
      view = upload(conn, ctx, ctx.yaml)

      assert has_element?(view, "#import-pipelines-pick")
      assert has_element?(view, "#import-pipelines-pipelines-none", "Create only")
      refute has_element?(view, "#import-release-pick")
    end

    test "a ticked change stays as it is saved", %{conn: conn} = ctx do
      view = upload(conn, ctx, ctx.yaml)
      mode(view, "overwrite_all")

      assert has_element?(view, "#import-pipelines-count-changed", "1")
      view |> element("#{ctx.card}-toggle") |> render_click()
      view |> element("#{ctx.card}-change-setting-priority") |> render_click()
      assert has_element?(view, "#import-pipelines-left-out", "1 change(s) kept as saved")

      apply_import(view)
      assert has_element?(view, "#import-results")

      reloaded = Ash.get!(Pipeline, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false)
      assert reloaded.priority == 20
      assert reloaded.description == "From the file"
    end

    test "a disabled pipeline the file writes has a card to tick", %{conn: conn} = ctx do
      ctx.saved
      |> Ash.Changeset.for_update(:update, %{enabled: false}, authorize?: false)
      |> Ash.update!(tenant: ctx.tenant.id)

      yaml = String.replace(ctx.yaml, "enabled: true\n", "enabled: false\n")
      view = upload(conn, ctx, yaml)
      mode(view, "overwrite_all")

      assert has_element?(view, "#{ctx.card}-pick")
      assert has_element?(view, "#import-pipelines-count-changed", "1")
    end

    test "a ticked pipeline is left out", %{conn: conn} = ctx do
      view = upload(conn, ctx, ctx.yaml)
      mode(view, "update_existing")

      view |> element("#{ctx.card}-pick") |> render_click()
      assert has_element?(view, "#import-pipelines-left-out", "1 pipeline(s) left out")
      # A plain file may leave out all of its pipelines.
      refute has_element?(view, "button[phx-click='apply_import'][disabled]")

      apply_import(view)

      assert Ash.get!(Pipeline, ctx.saved.id, tenant: ctx.tenant.id, authorize?: false).revision ==
               ctx.saved.revision
    end
  end

  test "an unticked test is marked and left out", %{conn: conn} = ctx do
    existing =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{tenant_id: ctx.tenant.id, name: "Kept", type: :mock, status_code: 200},
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: ctx.tenant.id)

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "test",
        "id" => existing.id,
        "name" => "Kept",
        "type" => "mock",
        "response" => %{"status_code" => 201}
      })

    view = upload(conn, ctx, yaml)
    mode(view, "update_existing")

    row = "#import-test-#{existing.id}"
    assert has_element?(view, "#import-tests-pick")
    assert has_element?(view, "#{row}-pick[checked]")

    view |> element("#{row}-pick") |> render_click()
    refute has_element?(view, "#{row}-pick[checked]")
    assert has_element?(view, "#import-tests-left-out", "1 test(s) left out")
    assert has_element?(view, "#import-preview-nothing-to-do", "left out")

    apply_import(view)

    assert Ash.get!(TestResource, existing.id, tenant: ctx.tenant.id, authorize?: false).status_code ==
             200
  end

  test "an unticked setting stays as it is here", %{conn: conn} = ctx do
    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "tenant_settings",
        "recording" => %{"recording_mode" => "record_selected"},
        "masking" => %{"mask_headers" => ["x-import-secret"]}
      })

    view = upload(conn, ctx, yaml)

    # The tile counts the settings that change, not the block.
    assert has_element?(view, "#import-preview-settings", "2")
    assert has_element?(view, "#import-settings-recording-recording_mode")
    assert has_element?(view, "#import-settings-recording-recording_mode-pick[checked]")
    view |> element("#import-settings-recording-recording_mode-pick") |> render_click()
    refute has_element?(view, "#import-settings-recording-recording_mode-pick[checked]")
    assert has_element?(view, "#import-preview-settings", "1")

    # A section unticked hides its fields, and comes back ticked.
    view |> element("#import-settings-masking-pick") |> render_click()
    refute has_element?(view, "#import-settings-masking-mask_headers")
    assert has_element?(view, "#import-preview-settings", "0")
    view |> element("#import-settings-masking-pick") |> render_click()
    assert has_element?(view, "#import-settings-masking-mask_headers")

    apply_import(view)

    tenant = Ash.get!(Tenant, ctx.tenant.id, authorize?: false)
    assert tenant.recording_mode == ctx.tenant.recording_mode
    assert tenant.mask_headers == ["x-import-secret"]
  end

  test "the assistant's switches are listed item by item, and an unticked item stays as it is",
       %{conn: conn} = ctx do
    {:ok, _} = ContextOverrides.disable(ctx.tenant.id, "conventions", ctx.admin)

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 10,
        "resource_type" => "tenant_settings",
        "assistant_switches" => %{"off" => ["tool:list_pipelines", "guide:large-bodies"]}
      })

    view = upload(conn, ctx, yaml)
    section = "#import-settings-assistant_switches"
    # An item's key has a colon, which a CSS id selector would read as a pseudo-class.
    field = &"[id='import-settings-assistant_switches-#{&1}']"
    pick = &"[id='import-settings-assistant_switches-#{&1}-pick']"

    assert has_element?(view, section, "Assistant context (items turned off)")
    assert has_element?(view, "#import-preview-settings", "3")
    assert has_element?(view, field.("conventions"))
    assert has_element?(view, field.("tool:list_pipelines"))
    assert has_element?(view, field.("guide:large-bodies"))

    view |> element(pick.("tool:list_pipelines")) |> render_click()
    refute has_element?(view, pick.("tool:list_pipelines") <> "[checked]")
    assert has_element?(view, "#import-preview-settings", "2")

    apply_import(view)

    assert ContextOverrides.disabled(ctx.tenant.id) == MapSet.new(["guide:large-bodies"])
  end
end
