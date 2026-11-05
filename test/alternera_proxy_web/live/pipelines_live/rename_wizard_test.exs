defmodule AlterneraProxyWeb.PipelinesLive.RenameWizardTest do
  @moduledoc """
  Renaming an input parameter in either editor (`PipelinesLive.RenameWizard`):
  the pipeline's own reads follow at once, and Save asks about the
  pipelines whose Call steps pass the old name, one at a time, saving the
  Yes ones with it in one transaction.

  async: false — an editing session runs, registered by its pipeline's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.RenameWizard

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Ada",
        email: "rename-wizard-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    callee =
      create!(tenant, "Lookup", %{
        parameters: [%{"name" => "part_no", "type" => "text", "kind" => "input"}],
        before: [
          %{
            "id" => "seen",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"x-part" => "${input.part_no}"}}]
            }
          }
        ]
      })

    caller =
      create!(tenant, "Orders", %{
        before: [
          %{
            "id" => "lookup",
            "plugin" => "call",
            "settings" => %{
              "pipeline_id" => to_string(callee.id),
              "inputs" => [%{"name" => "part_no", "value" => "42"}]
            }
          }
        ]
      })

    on_exit(fn ->
      for pipeline <- [callee, caller],
          pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, callee: callee, caller: caller}
  end

  defp create!(tenant, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}-#{tenant.id}.example.com"
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(tenant, pipeline),
    do: Ash.get!(Pipeline, pipeline.id, tenant: tenant.id, authorize?: false)

  defp passed(tenant, caller) do
    [%{"settings" => %{"inputs" => inputs}}] = stored(tenant, caller).before
    Enum.map(inputs, & &1["name"])
  end

  defp reads(tenant, callee) do
    [%{"settings" => %{"rewrites" => [%{"set" => %{"x-part" => read}}]}}] =
      stored(tenant, callee).before

    read
  end

  defp draft_document(tenant, pipeline) do
    Sessions.key(tenant.id, :pipeline, pipeline.id)
    |> Sessions.lookup()
    |> Session.snapshot()
    |> Map.fetch!(:document)
  end

  describe "on the canvas" do
    setup %{conn: conn, callee: callee} do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{callee}/flow")
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view
      |> element("#pipeline-flow-pipeline-parameter-0-name")
      |> render_change(%{"parameters" => %{"0" => %{"name" => "part"}}})

      %{view: view}
    end

    test "the pipeline's own reads follow the renamed parameter at once", ctx do
      [%{"settings" => %{"rewrites" => [%{"set" => set}]}}] =
        draft_document(ctx.tenant, ctx.callee)["before"]

      assert set == %{"x-part" => "${input.part}"}
    end

    test "Save asks about the caller; Yes saves both together", ctx do
      %{view: view, tenant: tenant} = ctx
      view |> element("#pipeline-flow-edit-save") |> render_click()

      assert has_element?(view, "#pipeline-flow-rename-wizard-item", ctx.caller.name)
      assert has_element?(view, "#pipeline-flow-rename-wizard-stored", "part_no")
      # Nothing is saved while the wizard asks.
      assert reads(tenant, ctx.callee) == "${input.part_no}"

      view |> element("#pipeline-flow-rename-wizard-yes") |> render_click()
      assert has_element?(view, "#pipeline-flow-rename-wizard-summary", "updated")
      view |> element("#pipeline-flow-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-flow-rename-wizard")
      assert reads(tenant, ctx.callee) == "${input.part}"
      assert passed(tenant, ctx.caller) == ["part"]
      # The callee's check ran before the caller was written: its warning
      # about the old name is not shown.
      refute render(view) =~ "passes part_no"
    end

    test "No saves the edited pipeline alone", ctx do
      %{view: view, tenant: tenant} = ctx
      view |> element("#pipeline-flow-edit-save") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-no") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-save") |> render_click()

      assert reads(tenant, ctx.callee) == "${input.part}"
      assert passed(tenant, ctx.caller) == ["part_no"]
    end

    test "Save only this pipeline skips the question", ctx do
      %{view: view, tenant: tenant} = ctx
      view |> element("#pipeline-flow-edit-save") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-save-only") |> render_click()

      refute has_element?(view, "#pipeline-flow-rename-wizard")
      assert reads(tenant, ctx.callee) == "${input.part}"
      assert passed(tenant, ctx.caller) == ["part_no"]
    end

    test "Cancel saves nothing", ctx do
      %{view: view, tenant: tenant} = ctx
      view |> element("#pipeline-flow-edit-save") |> render_click()
      render_click(view, "rename_wizard_cancel", %{})

      refute has_element?(view, "#pipeline-flow-rename-wizard")
      assert reads(tenant, ctx.callee) == "${input.part_no}"
    end

    test "a caller saved meanwhile is shown again before anything is saved", ctx do
      %{view: view, tenant: tenant} = ctx
      view |> element("#pipeline-flow-edit-save") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-yes") |> render_click()

      ctx.caller
      |> Ash.Changeset.for_update(:update, %{description: "moved"},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!(tenant: tenant.id)

      view |> element("#pipeline-flow-rename-wizard-save") |> render_click()

      assert has_element?(view, "#pipeline-flow-rename-wizard-item", ctx.caller.name)
      assert has_element?(view, "#pipeline-flow-rename-wizard", "changed since")
      assert reads(tenant, ctx.callee) == "${input.part_no}"
    end
  end

  describe "in the Parallel editor" do
    test "Save asks about the caller; Yes saves both together", ctx do
      %{conn: conn, tenant: tenant} = ctx
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.callee.id}/edit")

      view
      |> element("#pipeline-parameter-0-name")
      |> render_change(%{
        "_target" => ["parameters", "0", "name"],
        "parameters" => %{"0" => %{"name" => "part"}}
      })

      view |> form("#pipeline-editor-form") |> render_submit()

      assert has_element?(view, "#pipeline-rename-wizard-item", ctx.caller.name)
      view |> element("#pipeline-rename-wizard-yes") |> render_click()
      view |> element("#pipeline-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-rename-wizard")
      assert reads(tenant, ctx.callee) == "${input.part}"
      assert passed(tenant, ctx.caller) == ["part"]
    end
  end

  describe "event/2" do
    setup ctx do
      item = %{
        id: to_string(ctx.caller.id),
        name: "Orders",
        stored: %{sites: []},
        draft: nil,
        notes: [],
        updated_at: nil
      }

      wizard = %{
        callee: %{id: ctx.callee.id, name: "Lookup", tenant_id: ctx.tenant.id},
        renames: [{"part_no", "part"}],
        items: [item],
        index: 0,
        choices: %{item.id => %{update?: nil, carry?: true}},
        notice: nil,
        failure: nil,
        close?: false
      }

      %{wizard: wizard, item: item}
    end

    test "Save before every pipeline is answered goes back to the first open one", ctx do
      wizard = %{ctx.wizard | index: 1}

      assert {:ok, %{index: 0, notice: notice}} =
               RenameWizard.event(wizard, "rename_wizard_save", %{})

      assert notice =~ "Answer Yes or No"
    end

    test "a refused write names its pipeline; Save without it answers No for it", ctx do
      {:ok, wizard} = RenameWizard.event(ctx.wizard, "rename_wizard_answer", %{"answer" => "yes"})
      failed = RenameWizard.failed(wizard, 0, {:pipeline, ctx.item.id, "stale"})
      assert %{key: key, name: "Orders"} = failed.failure
      assert key == ctx.item.id

      assert {:ok, %{failure: nil, choices: choices}} =
               RenameWizard.event(failed, "rename_wizard_without", %{})

      assert choices[ctx.item.id].update? == false
    end

    test "settled/2 drops the warnings about a caller said Yes to", ctx do
      {:ok, wizard} = RenameWizard.event(ctx.wizard, "rename_wizard_answer", %{"answer" => "yes"})

      warning =
        "Pipeline Lookup: Orders (#{ctx.item.id}) step lookup passes part_no, which is not"

      other = "Something else"

      assert %{warnings: [^other]} =
               RenameWizard.settled(wizard, %{warnings: [warning, other]})
    end
  end
end
