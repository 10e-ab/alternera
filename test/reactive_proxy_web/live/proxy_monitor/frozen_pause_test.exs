defmodule ReactiveProxyWeb.ProxyMonitor.FrozenPauseTest do
  @moduledoc """
  Pause freezes the view, not just the broadcasts.

  Every monitor tab is rendered behind `:if={@active_tab == ...}`, so leaving a
  tab destroys the LiveComponent and returning to it re-runs its initial load.
  Suppressing live inserts therefore was not enough: the reload re-read the
  database and traffic recorded during the pause appeared anyway. The pause
  anchor in the URL is what keeps that reload showing the same rows.

  These tests derive their anchors from the rows' own UUIDv7 ids rather than
  from the wall clock. An earlier version paused by clicking and then recorded
  traffic, assuming "created later" meant "higher id" — under a full-suite run
  that assumption broke (observed: a row created after the click carrying an id
  timestamp ~17 minutes behind it), and the resulting failures looked exactly
  like a freeze leak. Anchoring between two known ids keeps what is being
  asserted independent of when anything actually ran.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Partition.UUIDv7

  @before_url "https://example.test/recorded-before-pause"
  @during_url "https://example.test/recorded-during-pause"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Pause User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # `before` is inside the frozen window, `during` is outside it — established
    # by their ids, not by the clock.
    before_row = create_http_exchange(tenant, %{url: @before_url})
    during_row = create_http_exchange(tenant, %{url: @during_url})

    {:ok,
     conn: log_in_user(conn, user),
     user: user,
     tenant: tenant,
     anchor: between(before_row, during_row)}
  end

  test "pausing puts the anchor in the URL and resuming takes it out", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")

    assert_anchor(toggle_pause(view))

    refute toggle_pause(view) |> Map.has_key?("paused_at")
  end

  test "a tab round trip while paused does not pull in traffic recorded after the anchor", %{
    conn: conn,
    anchor: anchor
  } do
    {:ok, view, _html} = live(conn, frozen_path(anchor))

    assert render(view) =~ @before_url
    refute render(view) =~ @during_url

    # Leave the HTTP tab and come back: the component is destroyed and re-created,
    # so this is the reload that used to leak the newer row onto the page.
    view |> element("[phx-click='switch_tab'][phx-value-tab='connections']") |> render_click()
    view |> element("[phx-click='switch_tab'][phx-value-tab='http']") |> render_click()

    html = render(view)

    assert html =~ @before_url
    refute html =~ @during_url
  end

  test "resuming reveals the traffic hidden by the anchor", %{conn: conn, anchor: anchor} do
    {:ok, view, _html} = live(conn, frozen_path(anchor))

    refute render(view) =~ @during_url

    toggle_pause(view)

    # The resume reload is a send_update round trip, so the row lands a beat later
    assert_eventually(fn -> assert render(view) =~ @during_url end)
  end

  test "a frozen URL is shareable — mounting it fresh shows the same rows", %{
    conn: conn,
    user: user,
    anchor: anchor
  } do
    {:ok, _view, _html} = live(conn, frozen_path(anchor))

    # A different session opening the same link sees the frozen view, not "now"
    {:ok, _fresh_view, html} = live(log_in_user(build_conn(), user), frozen_path(anchor))

    assert html =~ @before_url
    refute html =~ @during_url
  end

  test "landing on a different anchor reloads instead of keeping the old rows", %{
    conn: conn,
    anchor: anchor
  } do
    {:ok, view, _html} = live(conn, frozen_path(anchor))

    refute render(view) =~ @during_url

    # A later anchor — a colleague's link, or a history entry — covers both rows.
    # Patching to it while already paused must re-read, not keep the old window.
    render_patch(view, frozen_path(DateTime.add(anchor, 1, :hour)))

    assert_eventually(fn -> assert render(view) =~ @during_url end)
  end

  # An instant strictly between the two rows: after the first, before the second.
  defp between(earlier, later) do
    {:ok, earlier_at} = UUIDv7.to_datetime(earlier.id)
    {:ok, later_at} = UUIDv7.to_datetime(later.id)

    assert DateTime.compare(earlier_at, later_at) == :lt,
           "rows must be ordered by id for the anchor to sit between them"

    DateTime.add(earlier_at, 1, :millisecond)
  end

  defp frozen_path(%DateTime{} = anchor) do
    "/monitor?" <>
      URI.encode_query(%{
        "monitor_tab" => "http",
        "time_range" => "1440",
        "paused_at" => DateTime.to_unix(anchor, :millisecond)
      })
  end

  @patch_timeout 5_000

  # A pause click returns before the push_patch it triggers has been applied, so
  # anything depending on the view actually being frozen has to wait for it.
  #
  # Waiting for "the next patch" is not enough: the monitor patches for other
  # reasons too (row expansion, URL sync), and consuming one of those hands back
  # params with no anchor in them. So drain patches until one carries the pause
  # state the click asked for.
  defp toggle_pause(view) do
    want_anchor? = not paused?(view)

    view |> element("[phx-click='toggle_pause']") |> render_click()
    await_pause_state(view, want_anchor?)
  end

  defp paused?(view), do: render(view) =~ "(Paused)"

  defp await_pause_state(view, anchored?, attempts \\ 10) do
    params = current_params(view)

    cond do
      Map.has_key?(params, "paused_at") == anchored? ->
        params

      attempts > 0 ->
        await_pause_state(view, anchored?, attempts - 1)

      true ->
        flunk("no patch carried an anchor state of #{anchored?}")
    end
  end

  defp current_params(view) do
    case view |> assert_patch(@patch_timeout) |> URI.parse() do
      %URI{query: nil} -> %{}
      %URI{query: query} -> URI.decode_query(query)
    end
  end

  defp assert_anchor(params) do
    assert {anchor_ms, ""} = params |> Map.fetch!("paused_at") |> Integer.parse()
    assert anchor_ms > 0
  end

  defp create_http_exchange(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.test/",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    }

    ReactiveProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
