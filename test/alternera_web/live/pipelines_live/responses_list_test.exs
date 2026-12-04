defmodule AlterneraWeb.PipelinesLive.ResponsesListTest do
  @moduledoc """
  The Implementation's list of what a pipeline may answer
  (`ResponsesList`), in the Parallel editor and on the canvas: this
  pipeline's statuses with the steps that answer them, the pivot, the
  errors nothing answers, the outer pipeline around it with its own, and
  the proxy's answers; and the MCP tool that returns the same.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Editing.Sessions
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.Pipeline

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{tenant_id: tenant.id, name: "responses #{System.unique_integer([:positive])}"},
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "responses-list-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    host = "responses-list-#{tenant.id}.example.com"

    gate =
      create_pipeline(tenant, %{
        name: "gate",
        host_pattern: host,
        priority: 10,
        before: [%{"id" => "deny", "plugin" => "respond", "settings" => %{"status" => 401}}],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

    pipeline =
      create_pipeline(tenant, %{
        host_pattern: host,
        priority: 50,
        before: [%{"id" => "gone", "plugin" => "respond", "settings" => %{"status" => 410}}],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      })

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok,
     conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, gate: gate, user: user}
  end

  defp assert_list(view, list) do
    assert has_element?(view, "#{list}-own-status-410", "from")
    assert has_element?(view, "#{list}-own-status-410-from-before-0", "gone")
    assert has_element?(view, "#{list}-own-pivot", "the upstream's own status")
    assert has_element?(view, "#{list}-own-errors", "An error nothing answers")
    assert has_element?(view, "#{list}-outer-0", "Outer pipeline gate")
    assert has_element?(view, "#{list}-outer-0-status-401-from-before-0", "deny")
    # No reverse site matches: the forward proxy's sign-in.
    assert has_element?(view, "#{list}-proxy-0", "407")
    assert has_element?(view, "#{list}[data-statuses~='410'][data-statuses~='401']")

    # This pipeline first, then the outer pipelines, then the proxy.
    ids =
      view
      |> element(list)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[id$='-own'], [id$='-outer-0'], [id$='-proxy']")
      |> Enum.map(&(&1 |> LazyHTML.attribute("id") |> hd()))
      |> Enum.map(&String.replace_prefix(&1, String.trim_leading(list, "#"), ""))

    assert Enum.uniq(ids) == ["-own", "-outer-0", "-proxy"]
  end

  test "Parallel: a section at the end of the Details column", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    list = "#pipeline-responses"

    assert_list(view, list)

    assert has_element?(
             view,
             "#pipeline-editor-column-details #pipeline-responses-section #{list}"
           )

    refute has_element?(view, "#pipeline-editor-column-pipeline #{list}")
  end

  test "flow: a box at the end of the Pipeline panel", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    refute has_element?(view, "#pipeline-flow-responses-section")
    open_pipeline_panel(view)
    list = "#pipeline-flow-responses"

    assert_list(view, list)
    assert has_element?(view, "#pipeline-flow-details #pipeline-flow-responses-section #{list}")
    refute has_element?(view, "#pipeline-flow-section-implementation #{list}")
  end

  test "the heading names what the pivot adds, as a possessive", %{
    conn: conn,
    pipeline: pipeline,
    gate: gate
  } do
    fold = "#pipeline-flow-responses-section"

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    open_pipeline_panel(view)
    assert has_element?(view, fold, "and the upstream's")

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{gate}/flow")
    open_pipeline_panel(view)
    assert has_element?(view, fold, "and the inner pipelines'")
    refute has_element?(view, fold, "pipelines's")
  end

  test "the MCP tool returns the same", %{tenant: tenant, pipeline: pipeline} do
    actor = member_with_key(tenant, :tenant_admin)

    {:ok, result} =
      PipelinesTools
      |> Ash.ActionInput.for_action(:get_pipeline_responses, %{pipeline_id: pipeline.id},
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    assert [%{status: "410", from: [%{id: "gone", section: "before"}]}] = result.answers
    assert result.pivot == "upstream"
    assert [%{name: "gate", class: "matches", answers: [%{status: "401"}]}] = result.outer
    assert Enum.map(result.proxy, & &1.status) == ~w(407 429)
  end

  # The box sits in the Pipeline panel, which the Pipeline card opens.
  defp open_pipeline_panel(view) do
    render_hook(view, "select_node", %{"path" => "pipeline"})
  end
end
