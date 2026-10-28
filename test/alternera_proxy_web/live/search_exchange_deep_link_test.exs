defmodule AlterneraProxyWeb.SearchExchangeDeepLinkTest do
  @moduledoc """
  Tests for the `?exchange_id=` deep link ("View Exchange" from pipeline/test
  executions). The session's relative time range would hide older exchanges,
  so the search page derives a Custom Range (±1 hour) from the millisecond
  timestamp embedded in the UUIDv7 exchange id. Non-v7 ids drop the date
  filter entirely, and an explicit time_range in the link is respected.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-deep-link-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "UUIDv7 exchange_id derives a custom range around the embedded timestamp", %{
    conn: conn,
    user: user
  } do
    # 2026-08-08 10:52:07 UTC
    timestamp = ~U[2026-08-08 10:52:07Z]
    exchange_id = uuid_v7_for(timestamp)

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}")

    assert selected_time_range(view) == "custom"
    # Default display timezone is UTC, so the ±1h window renders verbatim.
    assert input_value(view, "filters[date_from]") == "2026-08-08T09:52"
    assert input_value(view, "filters[date_to]") == "2026-08-08T11:52"
    assert input_value(view, "filters[id]") == exchange_id
  end

  test "non-v7 exchange_id drops the date filter instead of crashing", %{
    conn: conn,
    user: user
  } do
    # Version nibble 4 — no embedded timestamp.
    exchange_id = "12345678-1234-4234-8234-123456789012"

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}")

    # No option matches the empty time_range, and no custom date inputs render.
    assert selected_time_range(view) == nil
    assert input_value(view, "filters[date_from]") == nil
    assert input_value(view, "filters[id]") == exchange_id
  end

  test "an explicit time_range in the link is respected", %{conn: conn, user: user} do
    exchange_id = uuid_v7_for(~U[2026-08-08 10:52:07Z])

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}&time_range=1440")

    assert selected_time_range(view) == "1440"
    assert input_value(view, "filters[date_from]") == nil
  end

  test "Clear drops the exchange_id alias so the filter cannot resurrect", %{
    conn: conn,
    user: user
  } do
    exchange_id = uuid_v7_for(~U[2026-08-08 10:52:07Z])

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}")
    assert input_value(view, "filters[id]") == exchange_id

    render_click(view, "clear_filters")
    path = assert_patch(view)

    refute path =~ "exchange_id="
    refute path =~ exchange_id
    assert input_value(view, "filters[id]") in [nil, ""]
    # The ±1h window only made sense together with the id — it goes too.
    assert selected_time_range(view) == "60"
    assert input_value(view, "filters[date_from]") == nil

    # A later URL rewrite (e.g. toggling the timeline) must not bring it back.
    render_click(view, "toggle_timeline")
    path = assert_patch(view)
    refute path =~ exchange_id
    assert input_value(view, "filters[id]") in [nil, ""]
  end

  test "Clear preserves a time range the user chose after the deep link", %{
    conn: conn,
    user: user
  } do
    exchange_id = uuid_v7_for(~U[2026-08-08 10:52:07Z])

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}&time_range=1440")

    render_click(view, "clear_filters")
    assert_patch(view)
    assert selected_time_range(view) == "1440"
  end

  test "a blank id param does not swallow the exchange_id alias", %{conn: conn, user: user} do
    exchange_id = uuid_v7_for(~U[2026-08-08 10:52:07Z])

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange_id}&id=")

    assert input_value(view, "filters[id]") == exchange_id
    assert selected_time_range(view) == "custom"
  end

  describe "deep links execute the search, not just populate the filters" do
    # The filters rendering correctly is not the same as the search running.
    # `should_reload` compares the incoming filters with the ones mount/3
    # already seeded from the same params, so a fully-specified URL matched
    # itself and the search was skipped: the user landed on an empty grid and
    # had to press Search. Bare `?exchange_id=` links only worked because
    # normalization adds `id` and a date range after mount, making the two
    # differ by accident.

    test "a fully specified link (the return_to shape) lands on results", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)
      now = DateTime.utc_now()

      url =
        "/search?date_from=#{format_local(DateTime.add(now, -3600))}" <>
          "&date_to=#{format_local(DateTime.add(now, 3600))}" <>
          "&exchange_id=#{exchange.id}&id=#{exchange.id}" <>
          "&search_tab=simple&time_range=custom"

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, url)

      assert_search_lands_on(view, "translate/v2/languages")
    end

    test "a bare exchange_id link still lands on results", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search?exchange_id=#{exchange.id}")

      assert_search_lands_on(view, "translate/v2/languages")
    end

    test "a plain visit still waits for the user to press Search", %{
      conn: conn,
      user: user,
      tenant: tenant
    } do
      # Only deep links auto-execute; opening /search must not run an
      # unfiltered query across the tenant's history.
      create_exchange(tenant)

      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/search")

      refute render(view) =~ "translate/v2/languages"
    end
  end

  defp create_exchange(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://translation.googleapis.com/language/translate/v2/languages",
      status_code: 200,
      request_headers: %{"host" => "translation.googleapis.com"},
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"ok": true}),
      response_time_us: 50_000,
      client_ip: "127.0.0.1",
      requested_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # The date inputs are datetime-local values in the user's timezone (UTC here).
  defp format_local(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%dT%H:%M")

  # Builds a UUIDv7 string whose first 48 bits encode the given timestamp.
  defp uuid_v7_for(%DateTime{} = dt) do
    hex =
      dt
      |> DateTime.to_unix(:millisecond)
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(12, "0")

    {t1, t2} = String.split_at(hex, 8)
    "#{t1}-#{t2}-7000-8000-000000000000"
  end

  # The search runs in chunks driven by messages to the LiveView, so results
  # land a beat after mount — asserting on the first render races the first
  # chunk under load.
  defp assert_search_lands_on(view, needle) do
    assert_eventually(fn -> assert render(view) =~ needle end)
  end

  defp selected_time_range(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|select[name="filters[time_range]"] option[selected]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end
end
