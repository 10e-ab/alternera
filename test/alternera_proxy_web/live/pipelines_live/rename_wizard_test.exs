defmodule AlterneraProxyWeb.PipelinesLive.RenameWizardTest do
  @moduledoc """
  Renaming an input parameter or a context name in either editor
  (`PipelinesLive.RenameWizard`): the pipeline's own reads follow at once,
  and Save asks about the pipelines that use the old name (callers whose
  Call steps pass it, pipelines inside that read it), one at a time, saving
  the Yes ones with it in one transaction.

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
      {:ok, view, _html} = live(conn, "/pipelines/#{ctx.callee.id}/flow?pipeline_layout=parallel")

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

  # A wrapper declaring and writing context `request_id`, and an endpoint
  # inside it that reads it.
  defp context_fixture(tenant) do
    host = "ctx-#{tenant.id}.example.com"

    wrapper =
      create!(tenant, "Request context", %{
        host_pattern: host,
        priority: 10,
        context: [%{"name" => "request_id", "type" => "text"}],
        before: [
          %{
            "id" => "write-id",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => ~s|return req.headers["x-id"]|,
              "targets" => [
                %{"output" => "body", "to" => %{"in" => "context", "name" => "request_id"}}
              ]
            }
          }
        ],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

    endpoint =
      create!(tenant, "Orders", %{
        host_pattern: host,
        conditions: [%{"type" => "path", "operator" => "equals", "pattern" => "/orders"}],
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "id=${context.request_id}"}
          }
        ]
      })

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, wrapper.id)),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    %{wrapper: wrapper, endpoint: endpoint}
  end

  describe "a context name on the canvas" do
    setup %{conn: conn, tenant: tenant} do
      %{wrapper: wrapper} = fixture = context_fixture(tenant)

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{wrapper}/flow")
      render_hook(view, "select_node", %{"path" => "pipeline"})

      view
      |> element("#pipeline-flow-pipeline-context-0-name")
      |> render_change(%{"context" => %{"0" => %{"name" => "trace"}}})

      Map.put(fixture, :view, view)
    end

    test "the wrapper's own write follows at once; Save asks about the pipeline inside", ctx do
      %{view: view, tenant: tenant} = ctx

      [%{"settings" => %{"targets" => [target]}}] = draft_document(tenant, ctx.wrapper)["before"]
      assert target["to"] == %{"in" => "context", "name" => "trace"}

      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert has_element?(view, "#pipeline-flow-rename-wizard", "Renamed context request_id")
      assert has_element?(view, "#pipeline-flow-rename-wizard-item", ctx.endpoint.name)
      assert has_element?(view, "#pipeline-flow-rename-wizard-stored", "reads")

      view |> element("#pipeline-flow-rename-wizard-yes") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-flow-rename-wizard")
      assert [%{"name" => "trace"}] = stored(tenant, ctx.wrapper).context

      assert [%{"settings" => %{"body" => "id=${context.trace}"}}] =
               stored(tenant, ctx.endpoint).implementation
    end
  end

  describe "a context name in the Parallel editor" do
    test "the wrapper's own write follows at once; Yes saves the pipeline inside", ctx do
      %{conn: conn, tenant: tenant} = ctx
      %{wrapper: wrapper, endpoint: endpoint} = context_fixture(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{wrapper.id}/flow?pipeline_layout=parallel")

      view
      |> element("#pipeline-context-0-name")
      |> render_change(%{
        "_target" => ["context", "0", "name"],
        "context" => %{"0" => %{"name" => "trace"}}
      })

      view |> form("#pipeline-editor-form") |> render_submit()

      assert has_element?(view, "#pipeline-rename-wizard-item", endpoint.name)
      view |> element("#pipeline-rename-wizard-yes") |> render_click()
      view |> element("#pipeline-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-rename-wizard")
      assert [%{"name" => "trace"}] = stored(tenant, wrapper).context

      [%{"settings" => %{"targets" => [target]}}] = stored(tenant, wrapper).before
      assert target["to"] == %{"in" => "context", "name" => "trace"}

      assert [%{"settings" => %{"body" => "id=${context.trace}"}}] =
               stored(tenant, endpoint).implementation
    end
  end

  # A pipeline that puts into store `orders` and reads it back, and one
  # that reads it.
  defp store_fixture(tenant) do
    store_step = fn id, operation ->
      %{
        "id" => id,
        "plugin" => "store",
        "settings" => %{"operation" => operation, "store" => "orders", "key" => "${path}"}
      }
    end

    writer =
      create!(tenant, "Keeper", %{
        before: [
          put_in(store_step.("keep", "put"), ["settings", "value"], "x"),
          store_step.("look", "get")
        ]
      })

    reader = create!(tenant, "Reader", %{before: [store_step.("look", "get")]})

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, writer.id)),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    %{writer: writer, reader: reader}
  end

  defp stores(tenant, pipeline),
    do: Enum.map(stored(tenant, pipeline).before, & &1["settings"]["store"])

  describe "a store renamed in a step on the canvas" do
    test "the pipeline's own reads follow at once; Save asks about the other user", ctx do
      %{conn: conn, tenant: tenant} = ctx
      %{writer: writer, reader: reader} = store_fixture(tenant)
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{writer}/flow")
      render_hook(view, "select_node", %{"path" => "before/0"})

      [keep | _] = stored(tenant, writer).before

      Phoenix.LiveView.send_update(view.pid, AlterneraProxyWeb.PipelinesLive.FlowStepEditor,
        id: "pipeline-flow-step-editor",
        step_settings_changed: {"before/0", Map.put(keep["settings"], "store", "sales")}
      )

      _ = render(view)

      assert Enum.map(draft_document(tenant, writer)["before"], & &1["settings"]["store"]) ==
               ["sales", "sales"]

      # The page follows the draft after a pause (`flow_follow_draft_ms`):
      # now, so that Save is enabled.
      send(view.pid, {:flow_follow_draft, Sessions.key(tenant.id, :pipeline, writer.id)})
      view |> element("#pipeline-flow-edit-save") |> render_click()
      assert has_element?(view, "#pipeline-flow-rename-wizard", "Renamed store orders")
      assert has_element?(view, "#pipeline-flow-rename-wizard-item", reader.name)
      assert has_element?(view, "#pipeline-flow-rename-wizard-general", "starts empty")

      view |> element("#pipeline-flow-rename-wizard-yes") |> render_click()
      view |> element("#pipeline-flow-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-flow-rename-wizard")
      assert stores(tenant, writer) == ["sales", "sales"]
      assert stores(tenant, reader) == ["sales"]
    end
  end

  describe "a store renamed in a step in the Parallel editor" do
    test "the pipeline's own reads follow at once; No leaves the other user", ctx do
      %{conn: conn, tenant: tenant} = ctx
      %{writer: writer, reader: reader} = store_fixture(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{writer.id}/flow?pipeline_layout=parallel")

      [_, key] =
        Regex.run(
          ~r/data-node-key="([^"]+)"/,
          view |> element("#pipeline-step-before-0") |> render()
        )

      [keep | _] = stored(tenant, writer).before

      Phoenix.LiveView.send_update(view.pid, AlterneraProxyWeb.PipelinesLive.Editor,
        id: "flow-parallel-#{writer.id}",
        step_settings_changed: {key, Map.put(keep["settings"], "store", "sales")}
      )

      _ = render(view)
      view |> form("#pipeline-editor-form") |> render_submit()

      assert has_element?(view, "#pipeline-rename-wizard-item", reader.name)
      view |> element("#pipeline-rename-wizard-no") |> render_click()
      view |> element("#pipeline-rename-wizard-save") |> render_click()

      refute has_element?(view, "#pipeline-rename-wizard")
      assert stores(tenant, writer) == ["sales", "sales"]
      assert stores(tenant, reader) == ["orders"]
    end
  end

  describe "a variable renamed in a To row in the Parallel editor" do
    test "the pipeline's reads follow and the save asks about nothing", ctx do
      %{conn: conn, tenant: tenant} = ctx

      pipeline =
        create!(tenant, "Regions", %{
          before: [
            %{
              "id" => "region",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => ~s|return req.headers["x-region"]|,
                "targets" => [
                  %{"output" => "body", "to" => %{"in" => "vars", "name" => "region"}}
                ]
              }
            },
            %{
              "id" => "use",
              "plugin" => "script",
              "settings" => %{"language" => "lua", "source" => "return vars.region"}
            }
          ],
          implementation: [
            %{
              "id" => "answer",
              "plugin" => "respond",
              "settings" => %{"status" => 200, "body" => "Region ${var.region}"}
            }
          ]
        })

      on_exit(fn ->
        if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)),
          do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
      end)

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      [_, key] =
        Regex.run(
          ~r/data-node-key="([^"]+)"/,
          view |> element("#pipeline-step-before-0") |> render()
        )

      # As the Script editor reports it: its one To row as `target`.
      settings = %{
        "language" => "lua",
        "source" => ~s|return req.headers["x-region"]|,
        "target" => %{"in" => "vars", "name" => "zone"}
      }

      Phoenix.LiveView.send_update(view.pid, AlterneraProxyWeb.PipelinesLive.Editor,
        id: "flow-parallel-#{pipeline.id}",
        step_settings_changed: {key, settings}
      )

      _ = render(view)
      view |> form("#pipeline-editor-form") |> render_submit()

      refute has_element?(view, "#pipeline-rename-wizard")
      saved = stored(tenant, pipeline)
      assert [_, %{"settings" => %{"source" => "return vars.zone"}}] = saved.before
      assert [%{"settings" => %{"body" => "Region ${var.zone}"}}] = saved.implementation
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
        pipeline: %{id: ctx.callee.id, name: "Lookup", tenant_id: ctx.tenant.id},
        changes: [{:input, "part_no", "part"}],
        notes: [],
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
