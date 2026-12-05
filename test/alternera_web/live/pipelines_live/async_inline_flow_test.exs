defmodule AlterneraWeb.PipelinesLive.AsyncInlineFlowTest do
  @moduledoc """
  An Async that holds its own steps on the canvas: its lane (`<path>/async`)
  takes a step, moves one and removes one, in the draft, and a save keeps
  them; a step inside opens in the step details.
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
  alias AlterneraWeb.PipelinesLive.FlowState

  defp inner(id), do: %{"id" => id, "plugin" => "return", "settings" => %{"value" => id}}

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "flow-async-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    loop = %{
      "id" => "loop",
      "type" => "async",
      "settings" => %{},
      "steps" => [inner("a"), inner("b")]
    }

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Flow async #{System.unique_integer([:positive])}",
          host_pattern: "flow-async-#{tenant.id}.example.com",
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

    render_click(view, "flow_move_by", %{"path" => "before/0/async/1", "step" => "-1"})
    assert [%{"id" => "b"}, %{"id" => "a"}] = draft_loop(key)["steps"]

    render_click(view, "flow_remove", %{"path" => "before/0/async/1"})
    assert [%{"id" => "b"}] = draft_loop(key)["steps"]

    render_click(view, "flow_save", %{})

    assert [%{"type" => "async", "settings" => settings, "steps" => [%{"id" => "b"}]}] =
             stored(tenant, pipeline.id).before

    refute Map.has_key?(settings, "inline")
  end

  test "the lane's picker adds a step, and offers neither Continue nor Upstream",
       %{conn: conn, pipeline: pipeline, key: key} do
    view = editing(conn, pipeline)

    render_hook(view, "flow_add_at", %{"list" => "before/0/async", "index" => "2"})
    refute has_element?(view, "#pipeline-flow-add-continue")
    refute has_element?(view, "#pipeline-flow-add-upstream")

    view |> element("#pipeline-flow-add-rewrite") |> render_click()
    assert [%{"id" => "a"}, %{"id" => "b"}, %{"plugin" => "rewrite"}] = draft_loop(key)["steps"]
  end

  test "a step inside opens in the step details", %{conn: conn, pipeline: pipeline} do
    view = editing(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "before/0/async/0"})
    assert has_element?(view, "#pipeline-flow-step-editor")
  end

  test "the Async's Run as lists the proxy users pipelines may act as",
       %{conn: conn, tenant: tenant, pipeline: pipeline} do
    runner =
      create_proxy_user(tenant, %{display_name: "audit-runner", pipelines_may_act_as: true})

    view = editing(conn, pipeline)
    render_hook(view, "select_node", %{"path" => "before/0"})

    assert has_element?(view, "select[id$='-proxy-user'] option[value='#{runner.id}']")
  end

  test "a run's steps on the Async step count as recorded steps of the flow" do
    started = %{
      "id" => "loop",
      "plugin" => "async",
      "path" => "before/0",
      "calls" => [
        %{"id" => "a", "path" => "before/0/async/0"},
        %{"id" => "x", "path" => "elsewhere/0"}
      ]
    }

    assert ["loop", "a"] =
             [started] |> FlowState.with_inline_steps() |> Enum.map(& &1["id"])
  end
end
