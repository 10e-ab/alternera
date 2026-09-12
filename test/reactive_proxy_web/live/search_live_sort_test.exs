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

  describe "sorting with a text filter active (chunked search)" do
    # A text filter (url/headers/body/query_params) routes the search through
    # the chunked scanner, which paginates from an in-memory accumulation.
    # Every one of those slices used to ignore the sort entirely, so with a
    # filter active the column headers did nothing at all.

    test "the chosen sort orders the rows, and survives a reload", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Creation order (= time order) is the reverse of response-time order,
      # so scan order and sorted order can never be confused.
      exchange(tenant, "https://chunked.example.test/slow", 900_000)
      Process.sleep(5)
      exchange(tenant, "https://chunked.example.test/mid", 500_000)
      Process.sleep(5)
      exchange(tenant, "https://chunked.example.test/fast", 100_000)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?url=chunked.example.test&time_range=60")

      await_rows(view, 3)
      assert url_order(view) == ["fast", "mid", "slow"], "default sort is newest first"

      render_click(view, "sort", %{"field" => "response_time_us", "direction" => "desc"})
      path = assert_patch(view)
      await_rows(view, 3)
      assert url_order(view) == ["slow", "mid", "fast"], "slowest first when sorted desc"

      {:ok, view2, _html} = live(conn, path)
      await_rows(view2, 3)

      assert url_order(view2) == ["slow", "mid", "fast"],
             "the sort must survive a reload, not snap back to newest first"
    end
  end

  defp exchange(tenant, url, response_time_us) do
    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: response_time_us,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The chunked scan delivers asynchronously; wait for the rows to land.
  defp await_rows(view, count, tries \\ 60) do
    if length(url_order(view)) >= count or tries == 0 do
      :ok
    else
      Process.sleep(20)
      await_rows(view, count, tries - 1)
    end
  end

  # Last path segment of each rendered row URL, in render order.
  defp url_order(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[data-col-id="url"] span[data-title-from-text]|)
    |> Enum.map(fn el -> el |> Floki.text() |> String.trim() |> Path.basename() end)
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
