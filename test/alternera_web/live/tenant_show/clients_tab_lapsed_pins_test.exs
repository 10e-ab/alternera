defmodule AlterneraWeb.TenantShow.ClientsTabLapsedPinsTest do
  @moduledoc """
  A per-client compiled-version pin keeps applying on the data plane after
  licensing stops covering `:compiled_clients`, and clearing one is never
  gated. So the tab of a client that HOLDS a pin keeps its Overrides section
  with a reduced selector (tenant default, or the pinned value as a
  non-selectable option), and the Clients page says that such pins exist; a
  client without pins shows no Overrides.

  Rows arrive from an async Task, so row assertions poll.
  """

  use AlterneraWeb.ConnCase, async: true
  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3, save_client: 2]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.Accounts.Client
  alias Alternera.Licensing

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp put_features(features), do: Licensing.put_test_override(:features, features)

  defp tab_path(tenant), do: "/tenants/#{tenant.id}?tenants_tab=clients"

  # Pinned while licensed: the write bypasses the policy the way a tenant that
  # WAS licensed would have passed it.
  defp pin!(user, tenant, attrs) do
    Client.update!(user, attrs, authorize?: false, tenant: tenant.id)
  end

  defp reload(user, tenant),
    do: Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)

  defp await_row(view, user) do
    assert_eventually(fn -> assert has_element?(view, "#edit-client-#{user.id}") end)
  end

  describe "unlicensed" do
    test "a pinned client keeps a selector that can only clear the pin", %{
      conn: conn,
      tenant: tenant
    } do
      pinned =
        tenant
        |> create_client()
        |> pin!(tenant, %{mock_version: 3, spy_version: 0})

      plain = create_client(tenant)
      put_features(%{compiled_clients: false})

      {:ok, page, _html} = live(conn, tab_path(tenant))
      await_row(page, pinned)
      await_row(page, plain)
      assert has_element?(page, "#clients-lapsed-pins-notice")

      view = open_client(conn, tenant, pinned)
      assert has_element?(view, "#p0-client-lapsed-pins")

      mock = "#p0-client-pin-mock"
      assert has_element?(view, "#{mock} option[value='']")
      assert has_element?(view, "#{mock} option[value='3'][selected][disabled]", "v3 (pinned)")
      # Two options and no more: nothing else can be selected.
      refute has_element?(view, "#{mock} option:nth-child(3)")

      assert has_element?(
               view,
               "#p0-client-pin-spy option[value='0'][selected][disabled]",
               "Interpreted (pinned)"
             )

      # The pinned option is disabled, so the form must be told the new value.
      save_client(view, %{"mock_version" => ""})
      refute has_element?(view, mock)

      reloaded = reload(pinned, tenant)
      assert reloaded.mock_version == nil
      assert reloaded.spy_version == 0

      # The spy pin is still held, so its selector and the page's notice stay.
      assert has_element?(view, "#p0-client-pin-spy")
      assert has_element?(page, "#clients-lapsed-pins-notice")

      save_client(view, %{"spy_version" => ""})
      refute has_element?(view, "#p0-client-overrides")
      assert reload(pinned, tenant).spy_version == nil

      assert_eventually(fn ->
        refute has_element?(page, "#clients-lapsed-pins-notice")
      end)
    end

    test "a client without pins shows no selector, and the page no notice", %{
      conn: conn,
      tenant: tenant
    } do
      plain = create_client(tenant)
      put_features(%{compiled_clients: false})

      {:ok, page, _html} = live(conn, tab_path(tenant))
      await_row(page, plain)
      refute has_element?(page, "#clients-lapsed-pins-notice")

      refute conn |> open_client(tenant, plain) |> has_element?("#p0-client-overrides")
    end

    test "pinning stays refused, also as a direct event", %{conn: conn, tenant: tenant} do
      pinned = tenant |> create_client() |> pin!(tenant, %{mock_version: 3})
      plain = create_client(tenant)
      put_features(%{compiled_clients: false})

      for {user, type, version} <- [
            {plain, "mock", "2"},
            {pinned, "mock", "7"},
            {pinned, "spy", "0"}
          ] do
        view = open_client(conn, tenant, user)

        # Past the rendered form, which offers no such value.
        view
        |> element("form#p0-client-name-form")
        |> render_change(%{"user" => %{"#{type}_version" => version}})

        save_client(view, %{})
      end

      assert reload(plain, tenant).mock_version == nil
      assert reload(pinned, tenant).mock_version == 3
      assert reload(pinned, tenant).spy_version == nil
    end
  end

  describe "licensed" do
    test "a pinned client gets neither the reduced selector nor the notice", %{
      conn: conn,
      tenant: tenant
    } do
      pinned = tenant |> create_client() |> pin!(tenant, %{mock_version: 3})
      put_features(%{compiled_clients: true})

      {:ok, page, _html} = live(conn, tab_path(tenant))
      await_row(page, pinned)
      refute has_element?(page, "#clients-lapsed-pins-notice")

      refute conn |> open_client(tenant, pinned) |> has_element?("#p0-client-lapsed-pins")
    end
  end
end
