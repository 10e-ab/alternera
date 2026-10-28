defmodule AlterneraProxyWeb.NativeFormSubmitTest do
  @moduledoc """
  The search and monitor filter forms name their inputs `filters[url]`,
  `filters[methods][]` and so on. Through the LiveView those arrive unwrapped,
  but when the socket is down — the browser's native submit, e.g. right after a
  server restart — the same form issues `GET /search?filters[url]=…`, which Plug
  parses into a nested map.

  That map used to reach `URI.encode_query/1` while the page rebuilt its current
  URI, raising `Protocol.UndefinedError` (String.Chars for Map) and serving a
  500 for the whole page.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-native-submit-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "a nested filters[...] query string renders instead of raising", %{
    conn: conn,
    user: user
  } do
    query =
      "filters[url]=example.com&filters[id]=&filters[time_range]=custom" <>
        "&filters[date_from]=2026-09-01T08:07&filters[date_to]=2026-09-01T10:07"

    conn = log_in_user(conn, user)

    # The dead render is where the crash happened; live/2 runs it first.
    assert html_response(get(conn, "/search?" <> query), 200)

    {:ok, view, _html} = live(conn, "/search?" <> query)
    render_async(view, 5_000)

    assert input_value(view, "filters[url]") == "example.com"
    assert input_value(view, "filters[date_from]") == "2026-09-01T08:07"
    assert input_value(view, "filters[date_to]") == "2026-09-01T10:07"
  end

  test "nested list filters survive the same round trip", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)

    {:ok, view, _html} =
      live(conn, "/search?filters[methods][]=POST&filters[methods][]=GET&filters[status]=200")

    assert input_value(view, "filters[status]") == "200"
    assert checked_methods(view) == ["GET", "POST"]
  end

  test "the monitor survives the same shape", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)

    assert html_response(get(conn, "/monitor?filters[status]=200&filters[methods][]=GET"), 200)
    assert {:ok, _view, _html} = live(conn, "/monitor?filters[status]=200")
  end

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp checked_methods(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="filters[methods][]"][checked]|)
    |> Floki.attribute("value")
    |> Enum.sort()
  end
end
