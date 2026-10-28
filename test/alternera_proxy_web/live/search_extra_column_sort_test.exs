defmodule AlterneraProxyWeb.SearchExtraColumnSortTest do
  @moduledoc """
  An extra column (`AlterneraProxyWeb.Search.ExtraColumns`) sorts like the
  type's own columns: its header is a sort control, a finished scan orders
  its rows in memory by the field, and a sort in the URL orders the query.
  The fixture's retry counts disagree with its age, so either order shows.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @marker "extra-column-sort.example.test"
  @header ~s([data-table-id="http-exchanges-stream"])

  setup %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})

    # Oldest first: r-a retried 3 times, r-b never, r-c 7 times.
    for {slug, retries} <- [{"r-a", 3}, {"r-b", 0}, {"r-c", 7}] do
      AlterneraProxy.Proxy.HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://#{@marker}/#{slug}",
        status_code: 200,
        response_time_us: 1_000,
        retry_count: retries,
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

      Process.sleep(2)
    end

    {:ok, conn: log_in_user(conn, user)}
  end

  test "a finished scan sorts by an extra column in memory", %{conn: conn} do
    {:ok, view, _html} =
      live(conn, "/search?url=#{@marker}&time_range=60&timeline_collapsed=true")

    wait_until(view, & &1.scan_complete)
    assert url_order(view) == ["r-c", "r-b", "r-a"]
    assert has_element?(view, ~s(#{@header} [data-col-id="retries"][role="button"]))

    render_click(view, "sort", %{"field" => "retry_count", "direction" => "desc"})
    assert url_order(view) == ["r-c", "r-a", "r-b"]

    render_click(view, "sort", %{"field" => "retry_count", "direction" => "asc"})
    assert url_order(view) == ["r-b", "r-a", "r-c"]
  end

  test "a sort by an extra column in the URL orders the search", %{conn: conn} do
    {:ok, view, _html} =
      live(
        conn,
        "/search?url=#{@marker}&time_range=60&timeline_collapsed=true" <>
          "&search_sort=retry_count&search_dir=asc"
      )

    wait_until(view, & &1.scan_complete)
    assert url_order(view) == ["r-b", "r-a", "r-c"]
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    cond do
      pred.(assigns(view)) -> :ok
      tries == 0 -> flunk("the search never finished")
      true -> Process.sleep(20) && wait_until(view, pred, tries - 1)
    end
  end

  # Last path segment of each rendered row URL, in render order.
  defp url_order(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#http-exchanges-stream [data-row-id] [data-col-id="url"]))
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim() |> String.split("/") |> List.last()))
  end
end
