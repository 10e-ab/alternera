defmodule ReactiveProxyWeb.SearchExchangeDeepLinkTest do
  @moduledoc """
  Tests for the `?exchange_id=` deep link ("View Exchange" from rule/test
  executions). The session's relative time range would hide older exchanges,
  so the search page derives a Custom Range (±1 hour) from the millisecond
  timestamp embedded in the UUIDv7 exchange id. Non-v7 ids drop the date
  filter entirely, and an explicit time_range in the link is respected.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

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
