defmodule AlterneraProxyWeb.SupportedProxyHeadersTest do
  @moduledoc """
  The tenant page's Auto-mock and staleness page documents the auto-mock
  headers. It is the only
  in-product reference for them, so a header that ships without a line here is
  a header nobody discovers.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.TestMatcher

  setup %{conn: conn} do
    unique = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "headers-#{unique}@test.com",
        name: "Headers Admin #{unique}",
        is_super_admin: true
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  test "every control header the proxy honours is listed", %{conn: conn, tenant: tenant} do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=automock")

    html = render(view)

    for header <- TestMatcher.control_headers() do
      assert html =~ header, "#{header} is not documented on the settings page"
    end
  end
end
