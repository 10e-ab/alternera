defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabExchangeCallsTest do
  @moduledoc """
  Linked calls in the monitor's HTTP tab (feature 043, T162/T163).

  A call a pipeline's Request step made is recorded with
  `parent_exchange_id` set to the exchange whose pipeline made it. The tab
  filters on it (`parent_exchange_id` in the URL, shown as a removable
  "Calls of" chip), an expanded call links back to its parent ("Called by"),
  and an expanded parent links to its calls ("N calls"), counted when the
  row is expanded.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.ListFixtures, only: [create_http_exchange: 2]

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Calls User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Created in order: exchange ids are UUIDv7, so the calls are newer than
    # their parent, as recorded calls always are.
    parent = create_http_exchange(tenant, %{url: "https://calls.example.test/parent"})
    plain = create_http_exchange(tenant, %{url: "https://calls.example.test/plain"})

    call_1 =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/one",
        parent_exchange_id: parent.id
      })

    call_2 =
      create_http_exchange(tenant, %{
        url: "https://billing.example.test/two",
        parent_exchange_id: parent.id
      })

    {:ok,
     conn: log_in_user(conn, user), parent: parent, plain: plain, call_1: call_1, call_2: call_2}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp toggle_row(view, exchange_id) do
    view
    |> element("[data-row-id='#{exchange_id}'] .main-row-content")
    |> render_click()
  end

  defp short(id), do: String.slice(id, 0, 8)

  # Every patch the view has pushed so far: an expansion publishes one of
  # its own, so the filter's is not necessarily the first.
  defp patches(view, acc \\ []) do
    path = assert_patch(view, 200)
    patches(view, [path | acc])
  rescue
    # assert_patch raises an ArgumentError when no patch arrives in time.
    ArgumentError -> Enum.reverse(acc)
  end

  describe "the Calls of filter" do
    test "the URL filter shows the calls of one exchange under a chip", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")

      assert has_element?(view, "#parent-exchange-filter-chip", "Calls of")
      assert has_element?(view, "#parent-exchange-filter-chip", short(ctx.parent.id))
      assert has_element?(view, row(ctx.call_1.id))
      assert has_element?(view, row(ctx.call_2.id))
      refute has_element?(view, row(ctx.parent.id))
      refute has_element?(view, row(ctx.plain.id))
    end

    test "removing the chip brings every row back and drops the URL param", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")

      view |> element("#remove-parent-exchange-filter") |> render_click()

      refute has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.parent.id))
      assert has_element?(view, row(ctx.plain.id))
      refute assert_patch(view) =~ "parent_exchange_id"
    end

    test "a change of the filter form keeps it", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")

      # A select applies at once (a text field waits out the debounce).
      view
      |> form("#filter-form", %{"filters" => %{"answered_by" => "upstream"}})
      |> render_change()

      assert has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.call_1.id))
      assert has_element?(view, row(ctx.call_2.id))
      refute has_element?(view, row(ctx.plain.id))
      refute has_element?(view, row(ctx.parent.id))
    end

    test "Clear removes it with the other filters", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")

      view |> element("[phx-click='clear_filters']") |> render_click()

      refute has_element?(view, "#parent-exchange-filter-chip")
      assert has_element?(view, row(ctx.plain.id))
    end

    test "a live call of the filtered exchange is shown, another's is not", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor?parent_exchange_id=#{ctx.parent.id}")

      ours = live_exchange("https://billing.example.test/live", ctx.parent.id)
      theirs = live_exchange("https://billing.example.test/other", ctx.plain.id)

      send(
        view.pid,
        {:stream_batch, :http_exchanges,
         %{
           messages: [{:new_exchange, ours}, {:new_exchange, theirs}],
           count: 2,
           dropped: 0
         }}
      )

      render(view)
      assert has_element?(view, row(ours.id))
      refute has_element?(view, row(theirs.id))
    end
  end

  describe "an expanded exchange" do
    test "a parent links to its calls, and the link filters to them", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")

      toggle_row(view, ctx.parent.id)
      assert has_element?(view, "#exchange-calls-#{ctx.parent.id}", "2 calls")
      refute has_element?(view, "#exchange-called-by-#{ctx.parent.id}")

      view |> element("#exchange-calls-#{ctx.parent.id}") |> render_click()

      assert has_element?(view, "#parent-exchange-filter-chip", short(ctx.parent.id))
      assert has_element?(view, row(ctx.call_1.id))
      refute has_element?(view, row(ctx.parent.id))
      assert Enum.any?(patches(view), &(&1 =~ "parent_exchange_id=#{ctx.parent.id}"))
    end

    test "a call links to its parent, which opens on its own, expanded", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")

      toggle_row(view, ctx.call_1.id)
      assert has_element?(view, "#exchange-called-by-#{ctx.call_1.id}", "Called by")
      assert has_element?(view, "#exchange-called-by-#{ctx.call_1.id}", short(ctx.parent.id))
      refute has_element?(view, "#exchange-calls-#{ctx.call_1.id}")

      view |> element("#exchange-called-by-#{ctx.call_1.id}") |> render_click()

      assert has_element?(view, row(ctx.parent.id) <> "[data-expanded]")
      refute has_element?(view, row(ctx.call_1.id))
      refute has_element?(view, row(ctx.plain.id))
      assert has_element?(view, "#id-filter[value='#{ctx.parent.id}']")
    end

    test "an exchange that is neither shows no call links", ctx do
      {:ok, view, _html} = live(ctx.conn, "/monitor")

      toggle_row(view, ctx.plain.id)
      assert has_element?(view, row(ctx.plain.id) <> "[data-expanded]")
      refute has_element?(view, "#exchange-call-links-#{ctx.plain.id}")
    end
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_answered_by_test.exs).
  defp live_exchange(url, parent_id) do
    %{
      id: Uniq.UUID.uuid7(),
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: 1000,
      upstream_protocol: "HTTP/1.1",
      client_protocol: "HTTP/1.1",
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_body_preview: nil,
      response_body_preview: nil,
      request_body_size: 0,
      response_body_size: 20,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now(),
      direction: :forward,
      pipelines_applied: false,
      applied_pipeline_ids: [],
      parent_exchange_id: parent_id
    }
  end
end
