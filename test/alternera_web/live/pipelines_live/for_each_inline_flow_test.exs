defmodule AlterneraWeb.PipelinesLive.ForEachInlineFlowTest do
  @moduledoc """
  A For each that holds its own steps on the canvas: its lane takes a step,
  moves one and removes one, in the draft; a save keeps them; and Make it a
  pipeline from the step's details moves them to a private pipeline.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Pipelines.Pipeline

  defp inner(id), do: %{"id" => id, "plugin" => "return", "settings" => %{"value" => id}}

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-loop-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    loop = %{
      "id" => "loop",
      "type" => "for_each",
      "settings" => %{
        "each" => %{"in" => "request_body", "path" => "$.items"},
        "targets" => []
      },
      "steps" => [inner("a"), inner("b")]
    }

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow loop #{System.unique_integer([:positive])}",
          host_pattern: "flow-loop-#{tenant.id}.example.com",
          priority: 50,
          before: [loop],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp editing(conn, pipeline) do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    render_click(view, "flow_edit", %{})
    view
  end

  defp draft_loop(key) do
    key
    |> Sessions.lookup()
    |> Session.snapshot()
    |> Map.fetch!(:document)
    |> Map.fetch!("before")
    |> hd()
  end

  defp stored(tenant, id), do: Ash.get!(Pipeline, id, tenant: tenant.id, authorize?: false)

  test "the lane moves and removes a step, and a save keeps the rest",
       %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
    view = editing(conn, pipeline)

    render_click(view, "flow_move_by", %{"path" => "before/0/each/1", "step" => "-1"})
    assert [%{"id" => "b"}, %{"id" => "a"}] = draft_loop(key)["steps"]

    render_click(view, "flow_remove", %{"path" => "before/0/each/1"})
    assert [%{"id" => "b"}] = draft_loop(key)["steps"]

    render_click(view, "flow_save", %{})

    assert [%{"type" => "for_each", "settings" => settings, "steps" => [%{"id" => "b"}]}] =
             stored(tenant, pipeline.id).before

    refute Map.has_key?(settings, "inline")
  end

  test "the lane's picker adds a step, and offers neither Continue nor Upstream",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = editing(conn, pipeline)

    render_hook(view, "flow_add_at", %{"list" => "before/0/each", "index" => "2"})
    refute has_element?(view, "#pipeline-flow-add-continue")
    refute has_element?(view, "#pipeline-flow-add-upstream")

    view |> element("#pipeline-flow-add-rewrite") |> render_click()
    assert [%{"id" => "a"}, %{"id" => "b"}, %{"plugin" => "rewrite"}] = draft_loop(key)["steps"]
  end

  test "a step inside opens in the step details",
       %{conn: conn, pipeline: pipeline} do
    view = editing(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "before/0/each/0"})
    assert has_element?(view, "#pipeline-flow-step-editor")
  end

  test "Make it a pipeline on the details: the draft calls a new private pipeline",
       %{conn: conn, tenant: tenant, pipeline: pipeline, key: key} do
    view = editing(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "before/0"})

    view |> element("#pipeline-flow-step-editor [id$='-make-pipeline']") |> render_click()
    render(view)

    assert %{"settings" => %{"pipeline_id" => id} = settings} = loop = draft_loop(key)
    refute Map.has_key?(settings, "inline")
    refute Map.has_key?(loop, "steps")

    made = stored(tenant, id)
    assert made.private
    assert [%{"id" => "a"}, %{"id" => "b"}] = made.implementation
    assert made.host_pattern == pipeline.host_pattern
    assert made.name == "#{pipeline.name} loop"

    render_click(view, "flow_save", %{})
    assert [%{"settings" => %{"pipeline_id" => ^id}} = saved] = stored(tenant, pipeline.id).before
    refute Map.has_key?(saved, "steps")
  end
end
