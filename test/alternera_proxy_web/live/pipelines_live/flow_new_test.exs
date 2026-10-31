defmodule AlterneraProxyWeb.PipelinesLive.FlowNewTest do
  @moduledoc """
  A new pipeline made in the flow view (`FlowState.new_pipeline/3`): the
  page `/pipelines/new/flow` and the Workbench's `pipeline-flow:new` open a
  blank pipeline on a draft of its own, in edit mode; Create saves it and
  the flow becomes the created pipeline's.

  async: false — an editing session runs, registered by its draft's key.
  """

  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.Workbench.PipelineFlowItem

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin}
  end

  defp set_meta(view, field, value) do
    view
    |> element("#pipeline-flow-pipeline-form")
    |> render_change(%{"_target" => ["pipeline", field], "pipeline" => %{field => value}})
  end

  test "opens a blank pipeline in edit mode, with Create", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")

    assert has_element?(view, ~s|[data-flow-node="pipeline"]|, "New pipeline")
    assert has_element?(view, "#pipeline-flow-actions #pipeline-flow-edit-save", "Create")
    refute has_element?(view, "#pipeline-flow-edit-discard")
    refute has_element?(view, "#pipeline-flow-edit-done")
    assert has_element?(view, "#pipeline-flow-mode-tests[disabled]")
    refute has_element?(view, "#pipeline-flow-open-editor")
    # The forward proxy's default: Upstream.
    assert has_element?(view, ~s|[data-flow-node="implementation/0"]|, "Upstream")
  end

  test "the bar names what to fix, and a refused Create marks the name", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    assert has_element?(view, ~s|[data-flow-node="match"]|, "no host yet")

    render_hook(view, "select_node", %{"path" => "pipeline"})
    render_click(view, "flow_set_host", %{"host_pattern" => "new.example.com"})

    assert has_element?(view, "#pipeline-flow-edit-problems", "Name is required")
    refute has_element?(view, "#pipeline-flow-pipeline-form", "Name is required")

    view |> element("#pipeline-flow-edit-save") |> render_click()

    assert has_element?(view, "#pipeline-flow-edit-notice", "Not saved: Name is required")
    refute has_element?(view, "#pipeline-flow-edit-notice", "attribute")
    assert has_element?(view, "#pipeline-flow-pipeline-form", "Name is required")
  end

  test "Specific hosts puts back a host typed before Any host", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "match"})
    render_click(view, "flow_set_host", %{"host_pattern" => "typed.example.com"})

    view |> element("#pipeline-flow-match-host-any") |> render_click()
    view |> element("#pipeline-flow-match-host-specific") |> render_click()

    assert has_element?(view, "#pipeline-flow-match-host-input[value='typed.example.com']")
  end

  test "Create saves the pipeline and opens its flow",
       %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "pipeline"})

    set_meta(view, "name", "Made in the flow")

    render_hook(view, "flow_add_at", %{"list" => "before", "index" => "0"})
    view |> element("#pipeline-flow-add-rewrite") |> render_click()

    # A pipeline needs its host: the save check says so until it is set.
    view |> element("#pipeline-flow-edit-save") |> render_click()
    assert has_element?(view, "#pipeline-flow-edit-notice", "Host pattern is required")

    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-host")
    |> render_change(%{"host_pattern" => "made.example.com"})

    assert {:error, {:live_redirect, %{to: "/pipelines/" <> rest}}} =
             view |> element("#pipeline-flow-edit-save") |> render_click()

    [id, "flow"] = String.split(rest, "/")
    created = Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)
    assert created.name == "Made in the flow"
    assert created.host_pattern == "made.example.com"
    assert [%{"plugin" => "rewrite"}] = created.before
  end

  test "a path condition offers its path as the path label, as in the editor",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/new/flow")
    render_hook(view, "select_node", %{"path" => "match"})

    view
    |> element("#pipeline-flow-match-add-condition")
    |> render_change(%{"condition_type" => "path"})

    [%{"_eid" => eid}] = :sys.get_state(view.pid).socket.assigns.flow.draft.conditions

    render_hook(view, "update_condition", %{
      "key" => eid,
      "field" => "pattern",
      "value" => "/orders"
    })

    render_hook(view, "select_node", %{"path" => "pipeline"})
    suggestion = "#pipeline-flow-pipeline-path-label-suggestion"
    assert has_element?(view, suggestion, "path: /orders")

    view |> element("#{suggestion} button") |> render_click()

    assert has_element?(view, "#pipeline-flow-pipeline-label-path input[value='/orders']")
    refute has_element?(view, suggestion)
  end

  test "a member who may not write pipelines cannot open one", %{conn: conn, tenant: tenant} do
    viewer = MaskingFixtures.member(tenant, "log_viewer")

    assert {:error, {:live_redirect, %{to: "/pipelines", flash: flash}}} =
             live(log_in_user(conn, viewer), ~p"/pipelines/new/flow")

    assert flash["error"] =~ "may not create pipelines"
  end

  describe "as a Workbench tab" do
    test "opens on a draft of its own and is re-keyed once created",
         %{tenant: tenant, admin: admin} do
      assert PipelineFlowItem.valid_id?("new")
      {:ok, state} = PipelineFlowItem.load("new", %{current_user: admin, tenant_id: tenant.id})

      key = PipelineFlowItem.key(state)
      assert "pipeline-flow:new:" <> uuid = key
      assert PipelineFlowItem.valid_id?("new:" <> uuid)
      assert PipelineFlowItem.title(state) == "Flow · New pipeline"
      assert state.editing?

      # A reload opens the same draft.
      {:ok, again} =
        PipelineFlowItem.load("new:" <> uuid, %{current_user: admin, tenant_id: tenant.id})

      assert PipelineFlowItem.key(again) == key

      saved =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Saved",
            host_pattern: "saved.example.com",
            priority: 100,
            implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, created} = FlowState.read(saved.id, admin, tenant.id)

      assert {:ok, ^created, [{:rekey, "pipeline-flow:" <> id}]} =
               PipelineFlowItem.handle_info({:flow_created, created}, %{state: state}, %{})

      assert id == saved.id
    end
  end
end
