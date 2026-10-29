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

  test "opening the editor keeps the table view and the expanded row", %{
    conn: conn,
    pipeline: pipeline
  } do
    # The editor is a patch on this LiveView, and handle_params re-reads the
    # view mode / sort / tab from params on every pass. A bare
    # /pipelines/:id/edit dropped the whole query string, so the list behind
    # the modal fell back to the labels view and the expansion was gone.
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    assert_patch(view)
    assert has_element?(view, ~s([data-row-id="#{pipeline.id}"][data-expanded]))

    # `open_editor` serves the edit route from the list (the row's own link
    # now opens the pipeline's flow).
    render_click(view, "open_editor", %{"id" => pipeline.id})

    assert assert_patch(view) =~ "/pipelines/#{pipeline.id}/edit?"

    assert has_element?(view, "#pipelines-table"),
           "the table view should survive opening the editor"

    assert has_element?(view, ~s([data-row-id="#{pipeline.id}"][data-expanded])),
           "the expanded row should survive opening the editor"
  end

  test "opening the New editor keeps the table view and the expanded row", %{
    conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    assert_patch(view)

    assert view
           |> element("#new-pipeline-link")
           |> render_click()

    assert_patch(view)

    assert has_element?(view, "#pipelines-table"),
           "the table view should survive opening the New editor"

    assert has_element?(view, ~s([data-row-id="#{pipeline.id}"][data-expanded])),
           "the expanded row should survive opening the New editor"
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
