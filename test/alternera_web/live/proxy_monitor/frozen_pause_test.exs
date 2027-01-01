defmodule AlterneraWeb.ProxyMonitor.FrozenPauseTest do
  @moduledoc """
  Pause freezes the view, not just the broadcasts.

  Every monitor tab is rendered behind `:if={@active_tab == ...}`, so leaving a
  tab destroys the LiveComponent and returning to it re-runs its initial load.
  Suppressing live inserts therefore was not enough: the reload re-read the
  database and traffic recorded during the pause appeared anyway. The pause
  anchor in the URL is what keeps that reload showing the same rows.

  These tests stamp both rows' ids explicitly instead of racing them into
  existence, because two separate timing hazards otherwise decide the outcome.

  Pausing by clicking and then recording traffic assumes "created later" means
  "higher id"; under a full-suite run that broke (observed: a row created after
  the click carrying an id timestamp ~17 minutes behind it). Deriving the anchor
  from the rows' own ids fixed that but left the second hazard: the frozen
  window's ceiling is `UUIDv7.upper_bound/1`, the LAST id of the anchor's
  millisecond, and the filter is `id <= ceiling`. An anchor of "one millisecond
  after the earlier row" therefore still covers the whole of the next
  millisecond — so whenever the two creates landed in adjacent milliseconds,
  which back-to-back Ash creates usually do, the row that is supposed to be
  outside the window was inside it. That failed ~4 runs in 5 with the file run
  on its own, and rarely under a loaded full suite, where the creates are slow
  enough to drift apart.

  Stamping the ids puts a known gap between the rows and the anchor squarely
  inside it, so nothing depends on how fast the machine is.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.UUIDv7TestHelper

  @before_url "https://example.test/recorded-before-pause"
  @during_url "https://example.test/recorded-during-pause"

  # Distance between the two rows, and between each row and the anchor. Large
  # enough that no scheduling delay can close it, small enough that both rows
  # stay well inside every window these tests ask for.
  @gap_ms 100

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Pause User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Both instants sit in the past, so a resumed (live) window — whose upper
    # bound is the real now — covers them as well as the frozen one does.
    during_at =
      DateTime.utc_now()
      |> DateTime.add(-@gap_ms, :millisecond)
      |> DateTime.truncate(:millisecond)

    before_at = DateTime.add(during_at, -@gap_ms, :millisecond)

    # `before` is inside the frozen window, `during` is outside it — established
    # by their stamped ids, not by the order the creates happened to finish in.
    create_http_exchange(tenant, before_at, %{url: @before_url})
    create_http_exchange(tenant, during_at, %{url: @during_url})

    {:ok,
     conn: log_in_user(conn, user),
     user: user,
     tenant: tenant,
     anchor: DateTime.add(before_at, div(@gap_ms, 2), :millisecond)}
  end

  test "pausing puts the anchor in the URL and resuming takes it out", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/monitor")
    render_async(view, 5_000)

    assert_anchor(toggle_pause(view))

    refute toggle_pause(view) |> Map.has_key?("paused_at")
  end

  test "a tab round trip while paused does not pull in traffic recorded after the anchor", %{
    conn: conn,
    anchor: anchor
  } do
    {:ok, view, _html} = live(conn, frozen_path(anchor))
    render_async(view, 5_000)

    assert render(view) =~ @before_url
    refute render(view) =~ @during_url

    # Leave the HTTP tab and come back: the component is destroyed and re-created,
    # so this is the reload that used to leak the newer row onto the page.
    view |> element("#monitor-tabs [phx-value-tab='connections']") |> render_click()
    view |> element("#monitor-tabs [phx-value-tab='http']") |> render_click()
    # The re-created tab reads its first page in a task again, which may not have
    # been started yet when the click is answered.
    assert_eventually(fn -> assert render(view) =~ @before_url end, timeout: 5_000)
    refute render(view) =~ @during_url
  end

  test "resuming reveals the traffic hidden by the anchor", %{conn: conn, anchor: anchor} do
    {:ok, view, _html} = live(conn, frozen_path(anchor))
    render_async(view, 5_000)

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
    {:ok, view, _html} = live(conn, frozen_path(anchor))
    render_async(view, 5_000)

    # A different session opening the same link sees the frozen view, not "now"
    {:ok, fresh_view, _html} = live(log_in_user(build_conn(), user), frozen_path(anchor))
    html = render_async(fresh_view, 5_000)

    assert html =~ @before_url
    refute html =~ @during_url
  end

  test "landing on a different anchor reloads instead of keeping the old rows", %{
    conn: conn,
    anchor: anchor
  } do
    {:ok, view, _html} = live(conn, frozen_path(anchor))
    render_async(view, 5_000)

    refute render(view) =~ @during_url

    # A later anchor — a colleague's link, or a history entry — covers both rows.
    # Patching to it while already paused must re-read, not keep the old window.
    render_patch(view, frozen_path(DateTime.add(anchor, 1, :hour)))

    assert_eventually(fn -> assert render(view) =~ @during_url end)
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

  # The id carries the instant the window filters on — `id <= upper_bound(to)`,
  # not `requested_at` — so it is stamped rather than left to insert time. The
  # timestamps are set to match so the row is coherent for anything that reads
  # them instead.
  defp create_http_exchange(tenant, %DateTime{} = at, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.test/",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: at,
      responded_at: at
    }

    Alternera.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, Map.merge(default_attrs, attrs))
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
