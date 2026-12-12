defmodule AlterneraWeb.TenantShow.ClientsTabRelayClientAddressTest do
  @moduledoc """
  The "Relay client address" checkbox of the create and edit client
  modals, and the badge the list shows for a client that has it.

  The flag is `Client.relay_client_address`: it lets a connection that
  authenticates as that client over the companion relay's channel assert the
  end client's address. It is off unless ticked, an unticked box on edit
  stores `false`, and no other action of the tab may change it.

  The relay channel needs the `:secure_relay` licence feature, so without it
  the box is not offered. A client that already holds the flag keeps the box in
  its edit modal, where it can only be switched off.

  The tab loads its rows via Task + send_update, so row assertions poll with
  `assert_eventually/1`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.Licensing

  @hint "Lets a connection that authenticates as this client over the companion relay's channel " <>
          "say which client it is carrying; that address is then recorded as the client's. " <>
          "Without it the address the proxy sees is recorded. Switch it on for the client the " <>
          "relay itself connects as."

  setup %{conn: conn} do
    tenant = create_tenant()

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  # Scoped to this test process and the LiveView it spawns, so the module
  # stays async.
  defp unlicense_secure_relay, do: Licensing.put_test_override(:features, %{secure_relay: false})

  # Mounted by each test AFTER its clients exist: the tab reads its rows
  # once, when it mounts.
  defp open_tab(conn, tenant) do
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=clients")
    view
  end

  defp tenant_clients(tenant) do
    Client
    |> Ash.Query.filter(tenant_id == ^tenant.id)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end

  defp reload_user(user, tenant) do
    Ash.get!(Client, user.id, tenant: tenant.id, authorize?: false)
  end

  defp open_create_modal(view) do
    view |> element("#new-client") |> render_click()
    assert has_element?(view, "form#create-client-form")
  end

  defp submit_create(view, params) do
    view
    |> form("form#create-client-form", %{"create_client_form" => params})
    |> render_submit()
  end

  # The row's edit button arrives with the async load.
  defp open_edit_modal(view, user) do
    assert_eventually(fn ->
      assert has_element?(view, "#edit-client-#{user.id}")
    end)

    view |> element("#edit-client-#{user.id}") |> render_click()
    assert has_element?(view, "form#edit-client-form")
  end

  defp submit_edit(view, params) do
    view
    |> form("form#edit-client-form", %{"edit_client_form" => params})
    |> render_submit()
  end

  describe "create modal" do
    test "offers the box unticked, after Test-control headers, with its label and hint", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      assert has_element?(view, "#create_client_relay_client_address")
      refute has_element?(view, "#create_client_relay_client_address[checked]")

      assert has_element?(
               view,
               "label[for='create_client_relay_client_address']",
               "Relay client address"
             )

      assert has_element?(view, "#create_client_relay_client_address_hint", @hint)

      # Directly after the Test-control headers control.
      assert has_element?(
               view,
               "#create_client_test_control_headers_field + " <>
                 "#create_client_relay_client_address_field"
             )
    end

    test "a ticked box stores the flag, and the list marks the client", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      submit_create(view, %{
        "display_name" => "Relay",
        "relay_client_address" => "true"
      })

      assert [user] = tenant_clients(tenant)
      assert user.relay_client_address == true
      assert user.test_control_headers == false

      assert_eventually(fn ->
        assert has_element?(
                 view,
                 "#client-relay-client-address-#{user.id}",
                 "Relay client address"
               )
      end)
    end

    test "an unticked box stores false, and the list does not mark the client", %{
      conn: conn,
      tenant: tenant
    } do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      # Submitted as the form stands: the hidden input beside the box sends
      # "false" for it.
      submit_create(view, %{"display_name" => "Mobile App"})

      assert [user] = tenant_clients(tenant)
      assert user.relay_client_address == false

      assert_eventually(fn ->
        assert has_element?(view, "#edit-client-#{user.id}")
      end)

      refute has_element?(view, "#client-relay-client-address-#{user.id}")
    end

    test "a failed create keeps the box ticked", %{conn: conn, tenant: tenant} do
      view = open_tab(conn, tenant)
      open_create_modal(view)

      submit_create(view, %{
        "display_name" => "No Methods",
        "method_password" => "false",
        "relay_client_address" => "true"
      })

      assert has_element?(view, "#create-client-error")
      assert has_element?(view, "#create_client_relay_client_address[checked]")
      assert tenant_clients(tenant) == []
    end
  end

  describe "edit modal" do
    test "shows the stored value", %{conn: conn, tenant: tenant} do
      on = create_client(tenant, %{relay_client_address: true})
      off = create_client(tenant, %{})
      view = open_tab(conn, tenant)

      open_edit_modal(view, on)
      assert has_element?(view, "#edit_client_relay_client_address[checked]")
      assert has_element?(view, "#edit_client_relay_client_address_hint", @hint)

      assert has_element?(
               view,
               "#edit_client_test_control_headers_field + " <>
                 "#edit_client_relay_client_address_field"
             )

      open_edit_modal(view, off)
      assert has_element?(view, "#edit_client_relay_client_address")
      refute has_element?(view, "#edit_client_relay_client_address[checked]")
    end

    test "unticking the box stores false", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{relay_client_address: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"relay_client_address" => "false"})

      refute has_element?(view, "form#edit-client-form")
      assert reload_user(user, tenant).relay_client_address == false

      assert_eventually(fn ->
        assert has_element?(view, "#edit-client-#{user.id}")
        refute has_element?(view, "#client-relay-client-address-#{user.id}")
      end)
    end

    test "ticking the box stores true", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"relay_client_address" => "true"})

      assert reload_user(user, tenant).relay_client_address == true

      assert_eventually(fn ->
        assert has_element?(view, "#client-relay-client-address-#{user.id}")
      end)
    end

    test "editing another field keeps the flag on", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{relay_client_address: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      # Only the name is changed; the box goes out as the modal rendered it.
      submit_edit(view, %{"display_name" => "Renamed"})

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Renamed"
      assert reloaded.relay_client_address == true
    end

    test "the two permission boxes are independent", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{test_control_headers: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"relay_client_address" => "true"})

      assert %{relay_client_address: true, test_control_headers: true} =
               reload_user(user, tenant)
    end
  end

  describe "list" do
    test "marks a client that has the flag and no other", %{conn: conn, tenant: tenant} do
      on = create_client(tenant, %{relay_client_address: true})
      off = create_client(tenant, %{})
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#edit-client-#{off.id}")

        assert has_element?(
                 view,
                 "#client-relay-client-address-#{on.id}",
                 "Relay client address"
               )
      end)

      refute has_element?(view, "#client-relay-client-address-#{off.id}")
      # Not the test-control badge: the two flags have a badge each.
      refute has_element?(view, "#client-test-control-#{on.id}")
    end
  end

  describe "the tab's other actions" do
    test "deactivating, activating and regenerating leave the flag on", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{relay_client_address: true})
      toggle = "button[phx-click='toggle_client'][phx-value-id='#{user.id}']"
      view = open_tab(conn, tenant)

      assert_eventually(fn -> assert has_element?(view, toggle) end)

      view |> element(toggle) |> render_click()
      assert %{active: false, relay_client_address: true} = reload_user(user, tenant)

      view |> element(toggle) |> render_click()
      assert %{active: true, relay_client_address: true} = reload_user(user, tenant)

      view |> element("#regenerate-client-#{user.id}") |> render_click()
      assert has_element?(view, "#new-client-credentials")
      assert reload_user(user, tenant).relay_client_address == true
    end
  end

  describe "without the :secure_relay licence feature" do
    test "the create modal does not offer the box, and a create stores false", %{
      conn: conn,
      tenant: tenant
    } do
      unlicense_secure_relay()
      view = open_tab(conn, tenant)
      open_create_modal(view)

      refute has_element?(view, "#create_client_relay_client_address")
      # The control beside it is not gated.
      assert has_element?(view, "#create_client_test_control_headers")

      submit_create(view, %{"display_name" => "Plain"})

      assert [user] = tenant_clients(tenant)
      assert user.relay_client_address == false
    end

    test "the edit modal of a client without the flag does not offer the box", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{})
      unlicense_secure_relay()
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)

      refute has_element?(view, "#edit_client_relay_client_address")
      assert has_element?(view, "#edit_client_test_control_headers")
    end

    test "a submit that asks for the flag anyway does not switch it on", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{})
      unlicense_secure_relay()
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)

      # Past the rendered form, which has no such field.
      view
      |> element("form#edit-client-form")
      |> render_submit(%{
        "edit_client_form" => %{
          "display_name" => "Forged",
          "method_password" => "true",
          "auth_match" => "any",
          "relay_client_address" => "true"
        }
      })

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Forged"
      assert reloaded.relay_client_address == false
    end

    test "a client that holds the flag keeps the box, the badge and the flag", %{
      conn: conn,
      tenant: tenant
    } do
      user = create_client(tenant, %{relay_client_address: true})
      unlicense_secure_relay()
      view = open_tab(conn, tenant)

      assert_eventually(fn ->
        assert has_element?(view, "#client-relay-client-address-#{user.id}")
      end)

      open_edit_modal(view, user)
      assert has_element?(view, "#edit_client_relay_client_address[checked]")
      assert has_element?(view, "#edit_client_relay_client_address_lapsed")

      # An unrelated edit, the box left as rendered, keeps the stored flag.
      submit_edit(view, %{"display_name" => "Still Relay"})

      reloaded = reload_user(user, tenant)
      assert reloaded.display_name == "Still Relay"
      assert reloaded.relay_client_address == true
    end

    test "a client that holds the flag can have it switched off", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{relay_client_address: true})
      unlicense_secure_relay()
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      submit_edit(view, %{"relay_client_address" => "false"})

      assert reload_user(user, tenant).relay_client_address == false

      # Gone for good while unlicensed: the box is no longer offered.
      open_edit_modal(view, user)
      refute has_element?(view, "#edit_client_relay_client_address")
    end

    test "licensed, the box carries no lapsed note", %{conn: conn, tenant: tenant} do
      user = create_client(tenant, %{relay_client_address: true})
      view = open_tab(conn, tenant)

      open_edit_modal(view, user)
      assert has_element?(view, "#edit_client_relay_client_address[checked]")
      refute has_element?(view, "#edit_client_relay_client_address_lapsed")
    end
  end
end
