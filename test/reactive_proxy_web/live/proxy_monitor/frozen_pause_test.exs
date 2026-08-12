defmodule ReactiveProxyWeb.ProxyMonitor.FrozenPauseTest do
  @moduledoc """
  Pause freezes the view, not just the broadcasts.

  Every monitor tab is rendered behind `:if={@active_tab == ...}`, so leaving a
  tab destroys the LiveComponent and returning to it re-runs its initial load.
  Suppressing live inserts therefore was not enough: the reload re-read the
  database and traffic recorded during the pause appeared anyway. The pause
  anchor in the URL is what keeps that reload showing the same rows.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  @before_url "https://example.test/recorded-before-pause"
  @during_url "https://example.test/recorded-during-pause"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Pause User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  test "pausing puts the anchor in the URL and resuming takes it out", %{
    conn: conn,
    user: user
  } do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")

    view |> element("[phx-click='toggle_pause']") |> render_click()
    assert_patched_with_anchor(view)

    view |> element("[phx-click='toggle_pause']") |> render_click()
    refute current_params(view) |> Map.has_key?("paused_at")
  end

  test "a tab round trip while paused does not pull in traffic recorded during the pause", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    create_http_exchange(tenant, %{url: @before_url})

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")

    assert render(view) =~ @before_url

    view |> element("[phx-click='toggle_pause']") |> render_click()

    # Traffic keeps being recorded while the operator reads the frozen page
    create_http_exchange(tenant, %{url: @during_url})

    # Leave the HTTP tab and come back: the component is destroyed and re-created,
    # so this is the reload that used to leak the new row onto the page.
    view |> element("[phx-click='switch_tab'][phx-value-tab='connections']") |> render_click()
    view |> element("[phx-click='switch_tab'][phx-value-tab='http']") |> render_click()

    html = render(view)

    assert html =~ @before_url
    refute html =~ @during_url
  end

  test "resuming reveals the traffic recorded during the pause", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")

    view |> element("[phx-click='toggle_pause']") |> render_click()
    create_http_exchange(tenant, %{url: @during_url})
    refute render(view) =~ @during_url

    view |> element("[phx-click='toggle_pause']") |> render_click()

    # The resume reload is a send_update round trip, so the row lands a beat later
    assert_eventually(fn -> assert render(view) =~ @during_url end)
  end

  test "a frozen URL is shareable — mounting it fresh shows the same rows", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    create_http_exchange(tenant, %{url: @before_url})

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")

    view |> element("[phx-click='toggle_pause']") |> render_click()
    frozen_params = current_params(view)

    create_http_exchange(tenant, %{url: @during_url})

    # A different session opening the same link sees the frozen view, not "now"
    {:ok, _fresh_view, html} =
      live(log_in_user(build_conn(), user), "/monitor?" <> URI.encode_query(frozen_params))

    assert html =~ @before_url
    refute html =~ @during_url
  end

  test "landing on a different frozen anchor reloads instead of keeping the old rows", %{
    conn: conn,
    user: user,
    tenant: tenant
  } do
    create_http_exchange(tenant, %{url: @before_url})

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/monitor")

    # Freeze early, before the second exchange exists
    view |> element("[phx-click='toggle_pause']") |> render_click()
    early_params = current_params(view)

    create_http_exchange(tenant, %{url: @during_url})

    # A later anchor — a colleague's link, or a history entry — covers both rows.
    # Patching to it while already paused must re-read, not keep the old window.
    later_params = Map.put(early_params, "paused_at", anchor_ms_now())

    {:ok, view, _html} =
      live(log_in_user(build_conn(), user), "/monitor?" <> URI.encode_query(early_params))

    refute render(view) =~ @during_url

    render_patch(view, "/monitor?" <> URI.encode_query(later_params))

    assert_eventually(fn -> assert render(view) =~ @during_url end)
  end

  defp anchor_ms_now do
    DateTime.utc_now() |> DateTime.to_unix(:millisecond) |> Integer.to_string()
  end

  defp assert_patched_with_anchor(view) do
    params = current_params(view)

    assert {anchor_ms, ""} = params |> Map.fetch!("paused_at") |> Integer.parse()
    assert anchor_ms > 0
  end

  defp current_params(view) do
    case assert_patch(view, 200) |> URI.parse() do
      %URI{query: nil} -> %{}
      %URI{query: query} -> URI.decode_query(query)
    end
  rescue
    # No patch pending: read the last known path instead
    _ -> %{}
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
