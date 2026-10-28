defmodule AlterneraProxyWeb.SearchLiveClearFiltersTest do
  @moduledoc """
  Regression test for the /search "Clear" button.

  The clear handler carried its own hand-written list of filter keys, which had
  drifted from `@default_filters` — "Connection ID" was missing. A missing key is
  never overridden when the new URL is built, so `connection_id` survived the
  clear in the URL (and was read back into the filters on the next navigation)
  even though the input looked empty. Clear now resets every filter in
  `@default_filters`.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-clear-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "clear removes the Connection ID filter from the form and the URL", %{
    conn: conn,
    user: user
  } do
    connection_id = Ecto.UUID.generate()

    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?connection_id=#{connection_id}")

    assert connection_id_value(view) == connection_id

    render_click(view, "clear_filters", %{})

    assert connection_id_value(view) == ""
    refute assert_patch(view) =~ "connection_id"
  end

  test "clear removes the other text filters from the URL", %{conn: conn, user: user} do
    conn = log_in_user(conn, user)
    {:ok, view, _html} = live(conn, "/search?url=example.com&status=404")

    render_click(view, "clear_filters", %{})

    patched_uri = assert_patch(view)
    refute patched_uri =~ "url=example.com"
    refute patched_uri =~ "status=404"
  end

  defp connection_id_value(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="filters[connection_id]"]|)
    |> Floki.attribute("value")
    |> List.first()
  end
end
