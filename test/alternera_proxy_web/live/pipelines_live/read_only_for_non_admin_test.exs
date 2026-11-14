defmodule AlterneraProxyWeb.PipelinesLive.ReadOnlyForNonAdminTest do
  @moduledoc """
  Writing a pipeline needs the tenant admin role; reading one does not.
  A `log_viewer` and a `test_admin` see the pipelines list and can open a pipeline,
  get no write controls, and have every write event refused when it is
  pushed by hand. A tenant admin is unaffected.

  The refusals asserted here come from the pages' own checks, so the tests
  hold whether or not the resource policy refuses the write as well.

  async: false — the node bulk actions run in an unsupervised Task, which
  only reaches the DB when the sandbox is in shared mode.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  require Ash.Query

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory
  import ExUnit.CaptureLog

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline

  @notify_timeout 5_000
  @non_admin_roles ["log_viewer", "test_admin"]

  @write_controls [
    "#new-pipeline-link",
    "#pipelines-import-link",
    "[phx-click='toggle_enabled']",
    "[phx-click='delete']",
    # The group's on/off switch: half-on here (one of two enabled), so it
    # enables them all. Shown to every member, with no event to a reader.
    "#pipelines-tree-node-enabled-0[phx-click='node_enable_pipelines']",
    "[phx-click='node_delete_pipelines']"
  ]

  setup do
    # The test env runs at `level: :none`. Module-scoped levels let the
    # refusals through without unmuting anything else.
    for module <- [
          AlterneraProxyWeb.PipelineWriteAccess,
          AlterneraProxyWeb.Components.VersionHistory
        ] do
      Logger.put_module_level(module, :warning)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    # Two pipelines sharing a host, so the default grouping puts them under one
    # tree group node (path "0").
    enabled_pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Readable A",
        host_pattern: "readonly.example.com",
        priority: 10,
        enabled: true
      })
      # The factory does not pass labels on.
      |> Ash.Changeset.for_update(:update, %{labels: %{"team" => "core"}},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

    disabled_pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Readable B",
        host_pattern: "readonly.example.com",
        priority: 20,
        enabled: false
      })

    {:ok,
     tenant: tenant, enabled_pipeline: enabled_pipeline, disabled_pipeline: disabled_pipeline}
  end

  defp sign_in(conn, tenant, role) do
    log_in_user(conn, MaskingFixtures.member(tenant, role))
  end

  defp pipelines(tenant) do
    Pipeline
    |> Ash.read!(tenant: tenant.id, authorize?: false)
    |> Enum.sort_by(& &1.priority)
  end

  # Everything a write could change, for "nothing changed" assertions.
  defp snapshot(tenant) do
    Enum.map(pipelines(tenant), fn pipeline ->
      Map.take(pipeline, [
        :id,
        :name,
        :host_pattern,
        :priority,
        :enabled,
        :labels,
        :conditions,
        :before,
        :after,
        :on_error,
        :updated_at
      ])
    end)
  end

  defp assert_refused(view, message) do
    assert_push_event(view, "notification", %{type: "error", message: msg}, @notify_timeout)
    assert msg == message
  end

  defp valid_pipeline_params(name) do
    %{
      "pipeline" => %{
        "name" => name,
        "host_pattern" => "written.example.com",
        "priority" => "5",
        "enabled" => "true"
      }
    }
  end

  for role <- @non_admin_roles do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "sees the pipelines in the tree view without write controls", %{conn: conn} = ctx do
        {:ok, view, _html} = live(conn, "/pipelines?pipelines_expanded=0")

        assert has_element?(view, "[data-tree-node='leaf']", "Readable A")
        assert has_element?(view, "[data-tree-node='leaf']", "Readable B")
        # The Pipeline link (its flow) is reading, not a write control.
        assert has_element?(view, "#pipeline-tree-pipeline-#{ctx.enabled_pipeline.id}")

        for selector <- @write_controls do
          refute has_element?(view, selector), "#{selector} is offered to a #{unquote(role)}"
        end

        # Reading is untouched: the pipeline can still be tested and filtered.
        assert has_element?(view, "[phx-click='test_pipeline']")
      end

      test "sees the pipelines in the table view without write controls", %{conn: conn} = ctx do
        id = ctx.enabled_pipeline.id

        {:ok, view, _html} =
          live(conn, "/pipelines?pipelines_view=table&pipelines_row_expanded=#{id}")

        assert has_element?(view, "#pipelines-table", "Readable A")
        assert has_element?(view, "#pipeline-status-#{id}[aria-checked='true'][disabled]")

        assert has_element?(
                 view,
                 "#pipeline-status-#{ctx.disabled_pipeline.id}[aria-checked='false'][disabled]"
               )

        assert has_element?(view, "#pipeline-details-flow-#{id}", "View pipeline")

        for selector <- @write_controls do
          refute has_element?(view, selector), "#{selector} is offered to a #{unquote(role)}"
        end
      end

      test "opens a pipeline read-only", %{conn: conn} = ctx do
        {:ok, view, _html} = live(conn, "/pipelines/#{ctx.enabled_pipeline.id}/edit")

        assert has_element?(view, "#pipeline-editor-read-only-note")
        assert has_element?(view, "fieldset#pipeline-editor-fields[disabled]")
        # Outside the fieldset, so it disables itself.
        assert has_element?(view, "#pipeline_enabled[disabled]")
        assert has_element?(view, "#pipeline_name[value='Readable A']")
        assert has_element?(view, "#pipeline-editor-cancel", "Close")
        refute has_element?(view, "#pipeline-editor-save")
        refute has_element?(view, "button[type='submit'][form='pipeline-editor-form']")
      end

      test "reads Configuration: nothing on the canvas edits", %{conn: conn} = ctx do
        {:ok, view, _html} = live(conn, ~p"/pipelines/#{ctx.enabled_pipeline}/flow")

        refute has_element?(view, "#pipeline-flow[data-editing=true]")
        refute has_element?(view, "[data-flow-slot]")
        refute has_element?(view, "[data-flow-branch-handle]")

        render_hook(view, "select_node", %{"path" => "match"})
        refute has_element?(view, "#pipeline-flow-match-add-condition")

        render_hook(view, "select_node", %{"path" => "pipeline"})
        refute has_element?(view, "#pipeline-flow-pipeline-form")
        refute has_element?(view, "#pipeline-flow-pipeline-parameters-add")
        refute has_element?(view, "#pipeline-flow-linked-exchange-form")
        assert has_element?(view, "#pipeline-flow-pipeline-labels", "team=core")
      end

      test "is sent back to the list from /pipelines/new", %{conn: conn, tenant: tenant} do
        before = snapshot(tenant)

        {result, log} =
          with_log(fn -> live(conn, "/pipelines/new") end)

        assert {:error, {:live_redirect, %{to: "/pipelines", flash: flash}}} = result
        assert flash["error"] == "You don't have permission to create pipelines"
        assert log =~ "/pipelines/new refused"
        assert snapshot(tenant) == before
      end

      test "has delete refused", %{conn: conn, tenant: tenant} = ctx do
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines")

        log =
          capture_log(fn ->
            render_click(view, "delete", %{"id" => ctx.enabled_pipeline.id})
            assert_refused(view, "You don't have permission to delete pipelines")
          end)

        assert log =~ "PipelinesLive delete refused"
        assert snapshot(tenant) == before
      end

      test "has the enable/disable toggle refused", %{conn: conn, tenant: tenant} = ctx do
        before = snapshot(tenant)

        for path <- ["/pipelines", "/pipelines?pipelines_view=table"] do
          {:ok, view, _html} = live(conn, path)

          log =
            capture_log(fn ->
              render_click(view, "toggle_enabled", %{"pipeline_id" => ctx.enabled_pipeline.id})
              assert_refused(view, "You don't have permission to enable or disable pipelines")
            end)

          assert log =~ "PipelinesLive toggle_enabled refused"
        end

        assert snapshot(tenant) == before
      end

      test "has reorder refused", %{conn: conn, tenant: tenant} do
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines")

        log =
          capture_log(fn ->
            render_click(view, "reorder", %{"from" => "0", "to" => "1"})
            assert_refused(view, "You don't have permission to reorder pipelines")
          end)

        assert log =~ "PipelinesLive reorder refused"
        assert snapshot(tenant) == before
      end

      test "has every node bulk action refused", %{conn: conn, tenant: tenant} do
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines")

        for {event, action} <- [
              {"node_enable_pipelines", "enable pipelines"},
              {"node_disable_pipelines", "disable pipelines"},
              {"node_delete_pipelines", "delete pipelines"}
            ] do
          log =
            capture_log(fn ->
              render_click(view, event, %{"path" => "0"})
              assert_refused(view, "You don't have permission to #{action}")
            end)

          assert log =~ "PipelinesLive #{event} refused"
        end

        # No bulk Task was started, so none can report back.
        refute_push_event(view, "notification", %{type: "success"}, 200)
        assert snapshot(tenant) == before
      end

      test "has save refused in the editor", %{conn: conn, tenant: tenant} = ctx do
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines/#{ctx.enabled_pipeline.id}/edit")

        log =
          capture_log(fn ->
            view
            |> with_target("[id^='pipeline-editor-component-']")
            |> render_submit("save", valid_pipeline_params("Overwritten"))

            assert_refused(view, "You don't have permission to change pipelines")
          end)

        assert log =~ "PipelinesLive.Editor save refused"
        assert snapshot(tenant) == before
        # Still on the pipeline, still read-only.
        assert has_element?(view, "#pipeline_name[value='Readable A']")
        refute has_element?(view, "#pipeline-editor-save")
      end

      test "has the editor's editing events refused", %{conn: conn, tenant: tenant} = ctx do
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines/#{ctx.enabled_pipeline.id}/edit")
        editor = with_target(view, "[id^='pipeline-editor-component-']")

        for {event, params} <- [
              {"validate", valid_pipeline_params("Changed")},
              {"add_label", %{"key" => "env", "value" => "prod"}},
              {"remove_label", %{"key" => "team"}},
              {"update_label_value", %{"key" => "team", "value" => "other"}},
              {"add_condition", %{"condition_type" => "path"}},
              {"remove_condition", %{"key" => "item_0"}},
              {"add_step",
               %{
                 "_target" => ["add_step", "before"],
                 "add_step" => %{"before" => "rewrite"}
               }},
              {"add_container", %{"type" => "choice", "list" => "before"}},
              {"move_node", %{"key" => "n1", "direction" => "down"}},
              {"drop_node", %{"key" => "n1", "list" => "after", "index" => "0"}},
              {"remove_node", %{"key" => "n1"}},
              {"add_branch", %{"key" => "n1"}},
              {"add_catch", %{"key" => "n1"}}
            ] do
          log =
            capture_log(fn ->
              render_click(editor, event, params)
              assert_refused(view, "You don't have permission to change pipelines")
            end)

          assert log =~ "PipelinesLive.Editor #{event} refused"
        end

        # The form state did not move either: the stored label is still the
        # only one shown, with its stored value.
        assert has_element?(view, "input[name='label_value_team'][value='core']")
        refute has_element?(view, "input[name='label_value_env']")
        assert has_element?(view, "#pipeline_name[value='Readable A']")
        assert snapshot(tenant) == before
      end

      test "can read the version history but not restore", %{conn: conn, tenant: tenant} = ctx do
        id = ctx.enabled_pipeline.id
        before = snapshot(tenant)
        {:ok, view, _html} = live(conn, "/pipelines/#{id}/edit")

        view |> element("button[phx-click='toggle_history']") |> render_click()

        assert has_element?(view, "#pipeline-history-#{id}")
        refute has_element?(view, "[phx-click='restore_version']")

        log =
          capture_log(fn ->
            view
            |> with_target("#pipeline-history-#{id}")
            |> render_click("restore_version", %{"version-id" => Ecto.UUID.generate()})

            assert_refused(view, "You don't have permission to restore pipeline versions")
          end)

        assert log =~ "restore_version refused"
        assert snapshot(tenant) == before
      end
    end
  end

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "gets every write control in the tree view", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_expanded=0")

      for selector <- @write_controls do
        assert has_element?(view, selector), "#{selector} is missing for a tenant admin"
      end

      assert has_element?(view, "#pipeline-tree-pipeline-#{ctx.enabled_pipeline.id}")
    end

    test "gets every write control in the table view", %{conn: conn} = ctx do
      id = ctx.enabled_pipeline.id

      {:ok, view, _html} =
        live(conn, "/pipelines?pipelines_view=table&pipelines_row_expanded=#{id}")

      assert has_element?(view, "#new-pipeline-link")
      assert has_element?(view, "#pipelines-import-link")
      assert has_element?(view, "#pipeline-status-toggle-#{id}[aria-checked='true']")
      assert has_element?(view, "#pipeline-details-flow-#{id}", "Edit")
      assert has_element?(view, "#pipeline-details-delete-#{id}")
      refute has_element?(view, "#pipeline-status-#{id}")
    end

    test "toggles and deletes a pipeline", %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

      view |> element("#pipeline-status-toggle-#{ctx.enabled_pipeline.id}") |> render_click()

      assert %{enabled: false} =
               Ash.get!(Pipeline, ctx.enabled_pipeline.id, tenant: tenant.id, authorize?: false)

      render_click(view, "delete", %{"id" => ctx.disabled_pipeline.id})
      assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
      assert msg == "Pipeline deleted successfully"

      assert [%{name: "Readable A"}] = pipelines(tenant)
    end

    test "runs a node bulk action", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/pipelines")

      view
      |> element("#pipelines-tree-node-enabled-0[phx-click='node_enable_pipelines']")
      |> render_click()

      assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
      assert msg == "Enabled 2 pipelines"
      assert Enum.all?(pipelines(tenant), & &1.enabled)
    end

    test "edits a pipeline", %{conn: conn, tenant: tenant} = ctx do
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.enabled_pipeline.id}/edit")

      refute has_element?(view, "#pipeline-editor-read-only-note")
      refute has_element?(view, "fieldset#pipeline-editor-fields[disabled]")
      assert has_element?(view, "#pipeline-editor-save", "Save")
      assert has_element?(view, "#pipeline-editor-cancel", "Close")

      view
      |> element("#pipeline-editor-form")
      |> render_submit(valid_pipeline_params("Renamed"))

      assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
      assert msg == "Pipeline updated successfully"

      assert %{name: "Renamed", host_pattern: "written.example.com", priority: 5} =
               Ash.get!(Pipeline, ctx.enabled_pipeline.id, tenant: tenant.id, authorize?: false)
    end

    test "creates a pipeline from /pipelines/new", %{conn: conn, tenant: tenant} do
      {:ok, view, _html} = live(conn, "/pipelines/new")

      assert has_element?(view, "#pipeline-editor-save", "Save")

      view
      |> element("#pipeline-add-step-implementation")
      |> render_change(%{
        "_target" => ["add_step", "implementation"],
        "add_step" => %{"implementation" => "upstream"}
      })

      view
      |> element("#pipeline-editor-form")
      |> render_submit(valid_pipeline_params("Brand New"))

      assert_push_event(view, "notification", %{type: "success", message: msg}, @notify_timeout)
      assert msg == "Pipeline created successfully"
      assert "Brand New" in Enum.map(pipelines(tenant), & &1.name)
    end

    test "is offered Restore in the version history", %{conn: conn, tenant: tenant} = ctx do
      # A second version, so there is something to restore to.
      ctx.enabled_pipeline
      |> Ash.Changeset.for_update(:update, %{name: "Readable A2"},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.enabled_pipeline.id}/edit")
      view |> element("button[phx-click='toggle_history']") |> render_click()

      # This pipeline's versions only: the tenant has two pipelines, and a
      # version of the other one is not in this page's history.
      [version | _] =
        Pipeline.Version
        |> Ash.Query.filter(version_source_id == ^ctx.enabled_pipeline.id)
        |> Ash.read!(tenant: tenant.id, authorize?: false)

      view
      |> element("[phx-click='toggle_expand'][phx-value-version-id='#{version.id}']")
      |> render_click()

      assert has_element?(view, "[phx-click='restore_version']")
    end
  end

  describe "a member whose role changes while the page is open" do
    test "is refused once demoted, although the controls are still shown", %{
      conn: conn,
      tenant: tenant,
      enabled_pipeline: pipeline
    } do
      user = MaskingFixtures.member(tenant, "tenant_admin")
      {:ok, view, _html} = live(log_in_user(conn, user), "/pipelines?pipelines_view=table")

      assert has_element?(view, "#pipeline-status-toggle-#{pipeline.id}")
      MaskingFixtures.set_role_unannounced(user, tenant, "log_viewer")
      before = snapshot(tenant)

      log =
        capture_log(fn ->
          view |> element("#pipeline-status-toggle-#{pipeline.id}") |> render_click()
          assert_refused(view, "You don't have permission to enable or disable pipelines")
        end)

      assert log =~ "PipelinesLive toggle_enabled refused"
      assert snapshot(tenant) == before
    end
  end
end
