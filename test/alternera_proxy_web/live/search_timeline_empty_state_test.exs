defmodule AlterneraProxyWeb.SearchTimelineEmptyStateTest do
  @moduledoc """
  The timeline's "no data" placeholder has to come back after the server
  clears the timeline.

  The placeholder used to live inside the hook container, which is
  `phx-update="ignore"`: LiveView never touches that subtree after mount, so
  once ApexCharts had drawn bars the placeholder was gone for good. Every
  path that resets `timeline_has_data` — a search timeout, a chunk error, a
  type switch, a collapse — left the previous search's bars on screen with
  no placeholder over them. It now renders as a sibling of the ignored
  container, so the assign toggles it on every render.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]

  alias AlterneraProxyWeb.Components.TimelineChart

  describe "timeline_chart/1 placeholder" do
    test "renders outside the ignored hook container when there is no data" do
      html = render_chart(has_data: false, loading: false)
      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.query(doc, "#t-empty") |> Enum.count() == 1
      # Not a descendant of the hook container: that subtree is frozen.
      assert LazyHTML.query(doc, "#t[phx-update=ignore] #t-empty") |> Enum.count() == 0
      assert LazyHTML.query(doc, "#t[phx-hook=TimelineChart]") |> Enum.count() == 1
      assert html =~ "No data to display"
    end

    test "is absent while loading and once there is data" do
      refute render_chart(has_data: false, loading: true) =~ ~s(id="t-empty")
      refute render_chart(has_data: true, loading: false) =~ ~s(id="t-empty")
    end

    test "shows the caller's empty message" do
      html = render_chart(has_data: false, loading: false, empty_message: "Nothing here yet.")
      assert html =~ "Nothing here yet."
    end
  end

  describe "SearchLive reset path" do
    setup do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "search-timeline-empty-#{System.unique_integer([:positive])}@test.com",
          current_tenant_id: tenant.id,
          timezone: "UTC"
        })

      {:ok, user: user, tenant: tenant}
    end

    test "a type switch after a search with data brings the placeholder back", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      ex = create_http_exchange(tenant, %{url: "https://empty-state.example.test/one"})

      {:ok, view, _html} = live(log_in_user(conn, user), "/search?url=empty-state.example.test")

      assert_row_rendered(view, ex.id)

      assigns =
        wait_until(view, &(&1.timeline_pending_request == nil and not &1.timeline_loading))

      assert assigns.timeline_has_data
      refute has_element?(view, "#timeline-chart-empty")

      render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
      assert_patch(view)

      assigns = wait_until(view, &(not &1.timeline_loading))
      refute assigns.timeline_has_data
      assert has_element?(view, "#timeline-chart-empty")
      # The hook container itself is untouched: same id, still ignored.
      assert has_element?(view, "#timeline-chart[phx-update=ignore][phx-hook=TimelineChart]")
      # And the client chart is re-initialised empty for the new type.
      assert_push_event(view, "timeline:init", %{graph_type: "messages"})
    end
  end

  defp render_chart(overrides) do
    assigns = Keyword.merge([id: "t", resolution: :minutes, graph: "requests"], overrides)
    render_component(&TimelineChart.timeline_chart/1, assigns)
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) ->
        assigns

      tries == 0 ->
        flunk(
          "condition never held; last assigns: " <>
            inspect(
              Map.take(assigns, [
                :search_loading,
                :timeline_loading,
                :timeline_pending_request,
                :timeline_has_data
              ])
            )
        )

      true ->
        Process.sleep(20)
        wait_until(view, pred, tries - 1)
    end
  end

  defp assert_row_rendered(view, exchange_id, tries \\ 200) do
    if render(view) =~ "data-row-id=\"#{exchange_id}\"" do
      :ok
    else
      if tries == 0 do
        flunk("exchange #{exchange_id} never appeared in the view")
      else
        Process.sleep(20)
        assert_row_rendered(view, exchange_id, tries - 1)
      end
    end
  end
end
