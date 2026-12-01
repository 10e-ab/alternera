defmodule AlterneraProxyWeb.Admin.AllowedAddressesPageTest do
  @moduledoc """
  Admin → Allowed addresses
  (`AlterneraProxyWeb.Admin.AllowedAddressesPage`): absent without the `:multi_user`
  gate, the configured hosts shown read-only with their source, the saved
  list checked on change and stored through
  `SystemSettings.put_ssrf_allowlist/1` on save.

  `async: false`: the tests set the `:ssrf_connect_allowlist` app env, the
  `SSRF_CONNECT_ALLOWLIST` variable and the VM-global saved-allowlist
  snapshot, and a save writes the singleton `installation_settings` row.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SsrfAllowlist
  alias AlterneraProxy.SystemSettings

  @path "/admin?admin_tab=allowed_addresses"
  @card "#system-ssrf-allowlist-card"
  @form "#ssrf-allowlist-form"

  setup %{conn: conn} do
    previous_config = Application.fetch_env(:alternera_proxy, :ssrf_connect_allowlist)
    previous_env = System.get_env("SSRF_CONNECT_ALLOWLIST")
    Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["localhost", "127.0.0.1"])
    System.delete_env("SSRF_CONNECT_ALLOWLIST")

    on_exit(fn ->
      SsrfAllowlist.clear_saved()

      case previous_config do
        {:ok, value} -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, value)
        :error -> Application.delete_env(:alternera_proxy, :ssrf_connect_allowlist)
      end

      if previous_env,
        do: System.put_env("SSRF_CONNECT_ALLOWLIST", previous_env),
        else: System.delete_env("SSRF_CONNECT_ALLOWLIST")
    end)

    unique_id = System.unique_integer([:positive])

    super_admin =
      create_user(%{
        email: "admin-ssrf-#{unique_id}@test.com",
        name: "Admin SSRF #{unique_id}",
        is_super_admin: true
      })

    {:ok, conn: log_in_user(conn, super_admin)}
  end

  defp features(overrides),
    do:
      Licensing.put_test_override(
        :features,
        Map.merge(Map.new(Licensing.configured_features()), overrides)
      )

  defp licensed(_context) do
    features(%{super_admin_bypass: true, multi_user: true})
    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, @path)
    view
  end

  defp text(view, selector) do
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  describe "the licensing gate" do
    test "without multi_user there is no System tab to hold it", %{conn: conn} do
      features(%{super_admin_bypass: false, multi_user: false, assistant: true})

      assert {:error, {:redirect, %{to: "/"}}} = live(conn, @path)
    end
  end

  describe "with multi_user" do
    setup :licensed

    test "has a page of its own, with its help link", %{conn: conn} do
      {:ok, view, html} = live(conn, @path)

      assert has_element?(view, "#admin-nav-allowed_addresses[aria-current='page']")
      assert has_element?(view, "#system-ssrf-allowlist-card")
      refute has_element?(view, "#system-email-card")
      refute has_element?(view, "#system-assistant-card")

      doc = LazyHTML.from_fragment(html)

      assert doc
             |> LazyHTML.query("#system-ssrf-allowlist-docs")
             |> LazyHTML.attribute("href") ==
               ["/docs/blocked-upstream-addresses#why-the-proxy-refuses-these-addresses"]

      assert doc
             |> LazyHTML.query("#{@card} a[href^='/docs/admin-users-and-tenants']")
             |> Enum.count() == 1
    end

    test "shows the configured hosts and that they come from the configuration",
         %{conn: conn} do
      view = open(conn)

      assert text(view, "#system-ssrf-allowlist-configured-hosts") =~ "localhost"
      assert text(view, "#system-ssrf-allowlist-configured-hosts") =~ "127.0.0.1"
      assert text(view, "#system-ssrf-allowlist-source") =~ "is not set"
    end

    test "names SSRF_CONNECT_ALLOWLIST as the source when it is set", %{conn: conn} do
      System.put_env("SSRF_CONNECT_ALLOWLIST", "localhost,127.0.0.1")
      view = open(conn)

      refute text(view, "#system-ssrf-allowlist-source") =~ "is not set"
      assert text(view, "#system-ssrf-allowlist-source") =~ "SSRF_CONNECT_ALLOWLIST"
    end

    test "an empty configured list reads none", %{conn: conn} do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [])
      view = open(conn)

      assert has_element?(view, "#system-ssrf-allowlist-configured-empty")
      refute has_element?(view, "#system-ssrf-allowlist-configured-hosts")
    end

    test "prefills the saved list, one host per line", %{conn: conn} do
      {:ok, _} = SystemSettings.put_ssrf_allowlist(["mule.local", "10.0.0.7"])
      view = open(conn)

      assert text(view, "#system-ssrf-allowlist-hosts") =~ "mule.local\n10.0.0.7"
    end

    test "a change lists the refused entries and marks those already in the environment",
         %{conn: conn} do
      view = open(conn)

      view
      |> form(@form, ssrf_allowlist: %{hosts: "http://a.lan\n169.254.169.254\nlocalhost\nok.lan"})
      |> render_change()

      errors = text(view, "#ssrf-allowlist-errors")
      assert errors =~ "http://a.lan"
      assert errors =~ "is a URL"
      assert errors =~ "169.254.169.254"
      assert errors =~ "never allowed"
      refute errors =~ "ok.lan"

      assert text(view, "#ssrf-allowlist-in-env") =~ "localhost"
    end

    test "valid entries clear the list of refused ones", %{conn: conn} do
      view = open(conn)

      view |> form(@form, ssrf_allowlist: %{hosts: "http://a.lan"}) |> render_change()
      assert has_element?(view, "#ssrf-allowlist-errors")

      view |> form(@form, ssrf_allowlist: %{hosts: "a.lan"}) |> render_change()
      refute has_element?(view, "#ssrf-allowlist-errors")
    end

    test "a save stores the normalised list and shows it", %{conn: conn} do
      view = open(conn)

      view
      |> form(@form, ssrf_allowlist: %{hosts: " Mule.local, 10.0.0.7\n\nmule.local "})
      |> render_submit()

      assert {:ok, ["mule.local", "10.0.0.7"]} = SystemSettings.read_ssrf_allowlist()
      assert SsrfAllowlist.saved() == ["mule.local", "10.0.0.7"]
      assert text(view, "#system-ssrf-allowlist-hosts") =~ "mule.local\n10.0.0.7"
      refute has_element?(view, "#ssrf-allowlist-errors")
    end

    test "a save stores entries with a port and a door as written", %{conn: conn} do
      view = open(conn)

      view
      |> form(@form, ssrf_allowlist: %{hosts: "mule.local:8081\ndb.local:5432@forward"})
      |> render_submit()

      assert {:ok, ["mule.local:8081", "db.local:5432@forward"]} =
               SystemSettings.read_ssrf_allowlist()

      assert SsrfAllowlist.saved() == ["mule.local:8081", "db.local:5432@forward"]

      assert text(view, "#system-ssrf-allowlist-hosts") =~
               "mule.local:8081\ndb.local:5432@forward"

      refute has_element?(view, "#ssrf-allowlist-errors")
    end

    test "an unknown door and a port of 0 are refused with a visible error", %{conn: conn} do
      {:ok, _} = SystemSettings.put_ssrf_allowlist(["kept.lan"])
      view = open(conn)

      view
      |> form(@form, ssrf_allowlist: %{hosts: "x.example@anywhere\nx.example:0"})
      |> render_change()

      errors = text(view, "#ssrf-allowlist-errors")
      assert errors =~ "x.example@anywhere"
      assert errors =~ "@forward, @reverse or @both"
      assert errors =~ "x.example:0"
      assert errors =~ "1 to 65535"

      view
      |> form(@form, ssrf_allowlist: %{hosts: "x.example@anywhere\nx.example:0"})
      |> render_submit()

      assert {:ok, ["kept.lan"]} = SystemSettings.read_ssrf_allowlist()
      assert text(view, "#ssrf-allowlist-errors") =~ "x.example@anywhere"
      assert text(view, "#ssrf-allowlist-errors") =~ "x.example:0"
    end

    test "the field's help says what an entry means, and the configured entries show as written",
         %{conn: conn} do
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, [
        "localhost@both",
        "a.lan:81"
      ])

      view = open(conn)

      syntax = text(view, "#system-ssrf-allowlist-syntax")
      assert syntax =~ "reverse site's upstream on any port"
      assert syntax =~ "@forward"
      assert syntax =~ "@both"
      assert syntax =~ "mule.local:8081"

      configured = text(view, "#system-ssrf-allowlist-configured-hosts")
      assert configured =~ "localhost@both"
      assert configured =~ "a.lan:81"
    end

    test "an invalid save stores nothing and lists the refused entries", %{conn: conn} do
      {:ok, _} = SystemSettings.put_ssrf_allowlist(["kept.lan"])
      view = open(conn)

      view
      |> form(@form, ssrf_allowlist: %{hosts: "new.lan\nhttp://bad.lan"})
      |> render_submit()

      assert {:ok, ["kept.lan"]} = SystemSettings.read_ssrf_allowlist()
      assert SsrfAllowlist.saved() == ["kept.lan"]
      assert text(view, "#ssrf-allowlist-errors") =~ "http://bad.lan"
      assert text(view, "#system-ssrf-allowlist-hosts") =~ "new.lan"
    end
  end
end
