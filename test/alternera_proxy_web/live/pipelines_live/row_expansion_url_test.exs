defmodule AlterneraProxyWeb.PipelinesLive.RowExpansionUrlTest do
  @moduledoc """
  Table-view row expansion on the Pipelines page is round-tripped through the URL
  (`pipelines_row_expanded`), so an expanded pipeline survives modals, navigation away
  and back, and reloads — the same contract the tree view already had via
  `pipelines_expanded`.

  The param carries only rows on the current page, so ids cannot accumulate
  from result sets the user has left behind.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Expandable Pipeline",
        host_pattern: "expand.example.com",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  test "opening the New editor keeps the table view and the expanded row", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    list = assert_patch(view)

    render_patch(view, String.replace_prefix(list, "/pipelines", "/pipelines/new"))

    assert has_element?(view, "#pipelines-table"),
           "the table view should survive opening the New editor"

    assert has_element?(view, ~s([data-row-id="#{pipeline.id}"][data-expanded])),
           "the expanded row should survive opening the New editor"
  end

  test "New Pipeline is a navigation to the new pipeline's flow, another LiveView", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    assert {:error, {:live_redirect, %{to: "/pipelines/new/flow?pipelines_view=table"}}} =
             view |> element("#new-pipeline-link") |> render_click()
  end

  test "a revision the list's address carried over does not stop New Pipeline", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/pipelines?revision=3")
    href = view |> element("#new-pipeline-link") |> render() |> LazyHTML.from_fragment()
    href = href |> LazyHTML.attribute("href") |> hd()

    assert {:ok, flow, _html} = live(conn, href)
    assert has_element?(flow, "#pipeline-flow-edit-save", "Create")
  end

  test "New Pipeline opened from another tenant's list creates in that tenant", %{
    conn: conn,
    tenant: tenant
  } do
    other = create_tenant(%{name: "B#{System.unique_integer([:positive])}"})
    admin = AlterneraProxy.MaskingFixtures.member(tenant, "tenant_admin")
    create_membership(admin, other, "tenant_admin")
    conn = log_in_user(conn, admin)

    list = "/pipelines?pipelines_view=table&pipeline_layout=parallel&tenant_id=#{other.id}"
    {:ok, view, _html} = live(conn, list)

    href =
      view
      |> element("#new-pipeline-link")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> hd()

    # What a Cmd-click opens, or the page with the Workbench off.
    assert "/pipelines/new/flow?" <> query = href
    assert %{"tenant_id" => tenant_id, "pipeline_layout" => "parallel"} = URI.decode_query(query)
    assert tenant_id == other.id

    {:ok, flow, _html} = live(conn, href)
    assert has_element?(flow, "#pipeline-flow[data-layout='parallel']")
    assert :sys.get_state(flow.pid).socket.assigns.flow.tenant_id == other.id
  end

  test "the row stays expanded after its own URL patch comes back", %{
    conn: conn,
    pipeline: pipeline
  } do
    # handle_params re-reads pipelines_row_expanded on every pass, including the
    # patch pushed by the toggle itself. The short ids it carries have to be
    # upgraded back to full ids or the row collapses the instant it expands.
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    assert_patch(view)

    assert render(view) =~ ~s(data-row-id="#{pipeline.id}"),
           "pipeline row should still be on the page"

    assert has_element?(view, ~s([data-row-id="#{pipeline.id}"][data-expanded])),
           "row collapsed after its own URL patch came back"
  end

  test "expanding a row writes its id to the URL and collapsing removes it", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    assert assert_patch(view) =~ "pipelines_row_expanded=#{short_id(pipeline.id)}"

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    refute assert_patch(view) =~ "pipelines_row_expanded"
  end

  test "a reload of the patched URL brings the row back expanded", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    path = assert_patch(view)

    {:ok, view2, _html} = live(conn, path)

    assert has_element?(view2, "[data-row-id='#{pipeline.id}'][data-expanded]"),
           "expected the pipeline row to be expanded after a reload"
  end

  test "an id that is not in the result set is pruned", %{conn: conn, pipeline: pipeline} do
    stale_id = Ecto.UUID.generate()

    {:ok, view, _html} =
      live(conn, "/pipelines?pipelines_view=table&pipelines_row_expanded=#{stale_id}")

    assert has_element?(view, "[data-row-id='#{pipeline.id}']")

    refute has_element?(view, "[data-expanded]"),
           "a stale id must not leave a row rendered as expanded"
  end

  # The URL carries only the last 12 hex characters of a row id — enough to tell
  # the loaded page's rows apart. Spelled out here rather than called from
  # ExpansionIds so the assertion checks the rule instead of mirroring it.
  defp short_id(id), do: id |> to_string() |> String.slice(-12, 12)
end
