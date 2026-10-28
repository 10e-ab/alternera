defmodule AlterneraProxyWeb.StaticVersionTest do
  @moduledoc """
  Getting open tabs onto a new deploy's JavaScript: a banner on a reconnect, a
  full page load on the next live navigation.

  `static_changed?/1` compares against the endpoint's cache manifest, which only
  PROD has; the page tests put one in place for their duration.
  """
  # `async: false`: the manifest lives in the endpoint's config, which every
  # concurrently running LiveView test would read.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.{Layouts, StaticVersion}

  describe "action/3" do
    test "current files need nothing, whatever the join" do
      assert StaticVersion.action(false, 0, nil) == :none
      assert StaticVersion.action(false, 3, nil) == :none
      assert StaticVersion.action(false, 0, "http://host/monitor") == :none
    end

    test "a reconnect after a deploy offers the reload" do
      assert StaticVersion.action(true, 1, nil) == :banner
    end

    # The client sends `_live_referer` on every rejoin of a view it navigated
    # to, so a reconnect of that view must still only get the banner.
    test "a reconnect of a view reached by live navigation offers it too" do
      assert StaticVersion.action(true, 2, "http://host/monitor") == :banner
    end

    test "the first join after a live navigation reloads" do
      assert StaticVersion.action(true, 0, "http://host/monitor") == :reload
    end

    # A page the old instance served, its socket answered by the new one:
    # reloading could loop for as long as the swap lasts.
    test "a first page load that still mismatches offers the reload" do
      assert StaticVersion.action(true, 0, nil) == :banner
      assert StaticVersion.action(true, 0, "") == :banner
    end
  end

  describe "the strip" do
    test "renders a Reload button" do
      html = render_component(&Layouts.new_version_strip/1, %{})

      assert html =~ "A new version of the app is available"
      assert html =~ "rp:reload"
    end
  end

  describe "the sign-in page" do
    setup :put_manifest

    # Its own live session, which `sign_in_route` builds; the hook is listed
    # there separately.
    test "offers a reload when the tab's files are older", %{conn: conn} do
      create_user(%{is_super_admin: true})
      conn = put_connect_params(conn, %{"_track_static" => tracked("old1111")})
      {:ok, lv, _html} = live(conn, "/sign-in")

      assert has_element?(lv, "#new-version-strip")
    end
  end

  describe "a page" do
    setup :put_manifest

    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "static-version-#{System.unique_integer([:positive])}@test.com",
          current_tenant_id: tenant.id
        })

      {:ok, conn: log_in_user(conn, user)}
    end

    test "shows no strip while the files are current", %{conn: conn} do
      conn = put_connect_params(conn, %{"_track_static" => tracked("new0000")})
      {:ok, lv, _html} = live(conn, "/docs")

      refute has_element?(lv, "#new-version-strip")
    end

    test "offers a reload when the tab's files are older", %{conn: conn} do
      conn = put_connect_params(conn, %{"_track_static" => tracked("old1111")})
      {:ok, lv, _html} = live(conn, "/docs")

      assert has_element?(lv, "#new-version-strip", "A new version of the app is available")
    end

    # The one authenticated page outside `<Layouts.app>` a signed-in user
    # reaches; it renders the strip itself (as does `SetupLive`).
    test "offers it on the change-password page too", %{conn: conn} do
      conn = put_connect_params(conn, %{"_track_static" => tracked("old1111")})
      {:ok, lv, _html} = live(conn, "/change-password")

      assert has_element?(lv, "#new-version-strip")
    end

    test "turns a live navigation into a full page load", %{conn: conn} do
      conn =
        put_connect_params(conn, %{
          "_track_static" => tracked("old1111"),
          "_live_referer" => "http://www.example.com/monitor"
        })

      assert {:error, {:redirect, %{to: "/docs?page=index"}}} = live(conn, "/docs?page=index")
    end
  end

  # What `phx.digest` gives PROD: the plain path to the digested one.
  defp put_manifest(_context) do
    Phoenix.Config.put(AlterneraProxyWeb.Endpoint, :cache_static_manifest_latest, %{
      "assets/js/app.js" => "assets/js/app-new0000.js",
      "assets/css/app.css" => "assets/css/app-new0000.css"
    })

    on_exit(fn ->
      Phoenix.Config.put(AlterneraProxyWeb.Endpoint, :cache_static_manifest_latest, nil)
    end)
  end

  defp tracked(digest) do
    [
      "http://www.example.com/assets/css/app-#{digest}.css?vsn=d",
      "http://www.example.com/assets/js/app-#{digest}.js?vsn=d"
    ]
  end
end
