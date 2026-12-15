defmodule AlterneraWeb.GuestClientTest do
  @moduledoc """
  A guest who handles a client's keys (plan 072 phase 9, screens 7 to 9):
  the admin gives the part on the person's page; the guest's Home shows the
  client and the header a Clients link; the client's page makes a key and
  shows it once, replaces one (the one before keeps working), ends and
  removes one after a "sure?" step, and keeps the key log; a client whose
  keys they do not handle is not found.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{ClientKeys, GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor
  alias AlterneraWeb.GuestLive.Client

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, shop_system} = Systems.create(tenant.id, admin, %{key: "web-shop", name: "Web shop"})
    shop = create_client(tenant, %{display_name: "Web shop"})
    other = create_client(tenant, %{display_name: "Warehouse"})

    {:ok, anna} =
      People.create(tenant.id, admin, %{
        name: "Anna Reed",
        email: "anna#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(anna, shop_system, admin, :decides)
    {:ok, _} = Guests.invite(anna, admin, %{"email" => anna.email})
    login = GuestLogins.of_person(tenant.id, anna.id)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    {:ok, anna} = People.get(tenant.id, admin, anna.id)
    {:ok, checkout, _text} = ClientKeys.make(tenant.id, shop.id, "checkout", admin)

    %{
      conn: conn,
      guest_conn: log_in_user(conn, user),
      tenant: tenant,
      admin: admin,
      anna: anna,
      user: user,
      shop: shop,
      other: other,
      checkout: checkout
    }
  end

  test "the admin gives the part on the person's page, and takes it away", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.admin), "/people/#{ctx.anna.id}?tab=roles")

    assert has_element?(view, "#person-clients-table")

    view
    |> form("#client-part-form", client_part: %{client: ctx.shop.id})
    |> render_submit()

    assert has_element?(view, "#client-part-#{ctx.shop.id}")
    assert {:ok, [_]} = People.client_parts(ctx.anna, ctx.admin)

    view |> element("#remove-client-part-#{ctx.shop.id}") |> render_click()
    refute has_element?(view, "#client-part-#{ctx.shop.id}")
  end

  test "without the part the client is not in the guest's view", ctx do
    {:ok, view, _html} = live(ctx.guest_conn, "/guest")
    refute has_element?(view, "#guest-clients")
    refute has_element?(view, "#guest-nav-clients")

    assert {:error, {:live_redirect, %{to: "/guest"}}} =
             live(ctx.guest_conn, "/guest/clients/#{ctx.shop.id}")
  end

  test "Home shows the client and the header links to it", ctx do
    {:ok, _} = People.set_client_part(ctx.anna, ctx.shop, ctx.admin, true)
    {:ok, view, _html} = live(ctx.guest_conn, "/guest")

    assert has_element?(view, "#guest-client-#{ctx.shop.id}", "Web shop")
    assert has_element?(view, "#guest-client-#{ctx.shop.id}", "key working")
    assert has_element?(view, "#guest-nav-clients[href='/guest/clients/#{ctx.shop.id}']")
  end

  test "the guest makes, replaces, ends and removes keys of their client", ctx do
    {:ok, _} = People.set_client_part(ctx.anna, ctx.shop, ctx.admin, true)
    {:ok, view, _html} = live(ctx.guest_conn, "/guest/clients/#{ctx.shop.id}")

    assert has_element?(view, "#guest-key-#{ctx.checkout.id}", "checkout")
    assert has_element?(view, "#guest-key-#{ctx.checkout.id}", "Works")

    # Make a key: shown once.
    view |> element("#guest-key-make") |> render_click()
    view |> form("#guest-key-form", key: %{name: "order status job"}) |> render_submit()
    assert has_element?(view, "#guest-key-once", "The key \"order status job\"")
    assert render(view) =~ "alternera_ck_"
    view |> element("#guest-key-saved") |> render_click()
    refute has_element?(view, "#guest-key-once")
    refute render(view) =~ ~r/alternera_ck_[A-Za-z0-9_-]{20,}/

    # Replace: the one before works until a date and can be ended now.
    view |> element("#guest-key-replace-#{ctx.checkout.id}") |> render_click()
    assert has_element?(view, "#guest-key-once", "The new key for \"checkout\"")
    assert has_element?(view, "#guest-key-#{ctx.checkout.id}", "the one before")
    assert has_element?(view, "#guest-key-#{ctx.checkout.id}", "Works until")

    # End it now asks first.
    view |> element("#guest-key-end_now-#{ctx.checkout.id}") |> render_click()
    assert has_element?(view, "#guest-key-end_now-#{ctx.checkout.id}", "Sure?")
    view |> element("#guest-key-end_now-#{ctx.checkout.id}") |> render_click()
    assert has_element?(view, "#guest-key-#{ctx.checkout.id}", "Ended")

    # Remove asks first, then the key is gone.
    view |> element("#guest-key-remove-#{ctx.checkout.id}") |> render_click()
    view |> element("#guest-key-remove-#{ctx.checkout.id}") |> render_click()
    refute has_element?(view, "#guest-key-#{ctx.checkout.id}")

    html = view |> element("#guest-client-log") |> render()
    assert html =~ "You removed a key"
    assert html =~ "You ended a key"
    assert html =~ "You replaced the key"
    assert html =~ "You made the key"
    assert html =~ "Tom Baker made the key"
    # Each line says when, to the minute.
    assert html =~ ~r/\d{1,2} \w{3} \d{2}:\d{2} UTC/
  end

  test "a key log line names a person by name and keeps an address as written" do
    entry = %{who: %{name: nil, email: "admin@example.com"}, what: :made, name: "checkout"}

    assert Client.log_line(entry, %{id: "me"}) =~
             ~r/^admin@example\.com made/

    named = %{entry | who: %{name: "Tom Baker", email: "tom@example.com"}}
    assert Client.log_line(named, %{id: "me"}) =~ ~r/^Tom Baker made/
  end

  test "another client stays out of the guest's view", ctx do
    {:ok, _} = People.set_client_part(ctx.anna, ctx.shop, ctx.admin, true)

    assert {:error, {:live_redirect, %{to: "/guest"}}} =
             live(ctx.guest_conn, "/guest/clients/#{ctx.other.id}")
  end
end
