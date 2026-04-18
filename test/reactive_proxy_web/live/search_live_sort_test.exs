defmodule ReactiveProxyWeb.SearchLiveSortTest do
  @moduledoc """
  Regression tests for the /search Timestamp column sort behavior.

  Covers two bugs that were both present before:

    1. Clicking the Timestamp header only sorted once — subsequent clicks
       failed to toggle the direction because the column emitted
       `field=requested_at` but the LiveView parsed it as `:id`.

    2. When the result set was too large (sort_restricted = true) every
       column (including Timestamp) was locked, with no way to order by
       time. Timestamp should remain sortable because it is indexed.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-sort-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  describe "Timestamp column sort" do
    test "header is clickable and targets the sort event", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      timestamp_header = timestamp_header_selector(view)

      assert timestamp_header,
             "Expected the Timestamp column header to be rendered with phx-click=\"sort\""

      assert attr(timestamp_header, "phx-value-field") == "requested_at"
    end

    test "clicking toggles direction on every click", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      # Default sort is requested_at/desc, so the first click should switch to asc.
      assert attr(timestamp_header_selector(view), "phx-value-direction") == "asc"

      render_click(view, "sort", %{"field" => "requested_at", "direction" => "asc"})
      assert attr(timestamp_header_selector(view), "phx-value-direction") == "desc"

      render_click(view, "sort", %{"field" => "requested_at", "direction" => "desc"})
      assert attr(timestamp_header_selector(view), "phx-value-direction") == "asc"
    end

    test "remains sortable when sort_restricted is true", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      :sys.replace_state(view.pid, fn state ->
        socket = state.socket
        new_socket = %{socket | assigns: Map.put(socket.assigns, :sort_restricted, true)}
        %{state | socket: new_socket}
      end)

      # Re-render by sending a harmless event.
      render_click(view, "sort", %{"field" => "requested_at", "direction" => "asc"})

      header = timestamp_header_selector(view)

      assert header, "Timestamp header should still carry phx-click when restricted"
      assert attr(header, "phx-value-field") == "requested_at"
    end

    test "non-timestamp columns are locked when sort_restricted is true", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      :sys.replace_state(view.pid, fn state ->
        socket = state.socket
        new_socket = %{socket | assigns: Map.put(socket.assigns, :sort_restricted, true)}
        %{state | socket: new_socket}
      end)

      render_click(view, "sort", %{"field" => "requested_at", "direction" => "asc"})

      # Method column should have no phx-click when restricted.
      assert render(view)
             |> Floki.parse_fragment!()
             |> Floki.find(~s|[data-col-id="method"][phx-click]|) == []
    end
  end

  # Return the Floki element tuple for the Timestamp header (the column div carrying
  # phx-click="sort"), or nil if it isn't clickable.
  defp timestamp_header_selector(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[data-col-id="timestamp"][phx-click="sort"]|)
    |> List.first()
  end

  defp attr(nil, _name), do: nil

  defp attr(element, name) do
    element |> Floki.attribute(name) |> List.first()
  end
end
