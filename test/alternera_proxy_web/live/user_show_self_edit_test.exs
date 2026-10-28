defmodule AlterneraProxyWeb.UserShowSelfEditTest do
  @moduledoc """
  A super admin can edit their OWN details from the admin user page.

  The Edit affordance used to be hidden whenever the page showed your own
  account, which left a single-super-admin installation — every Free one, and
  most licensed ones — with no way to change the administrator's login email
  at all: the confirmed self-service flow in Settings → Security needs a
  confirmation link, and when that was written a link was never delivered
  without a configured relay. (Today, with email off under Admin → System, the
  self-service change applies at once; this edit stays the path that needs no
  current password and no working mail.)

  The edit runs the primary `:update` action, which the confirmation add-on
  auto-confirms, so the new address is the sign-in address the moment it is
  saved. That action carries the same blank/`@`/control-character refusals as
  `:change_email` precisely because it can now be aimed at your own login.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.TenantDeletionFixtures, only: [enable_super_admin_bypass!: 0]

  alias AlterneraProxy.Accounts.User

  @edit_link "button[phx-click='edit_section'][phx-value-section='user_details']"
  @form "#edit-user-details-form"

  setup %{conn: conn} do
    enable_super_admin_bypass!()
    home = create_tenant()
    admin = create_user(%{is_super_admin: true, current_tenant_id: home.id})
    other = create_user(%{current_tenant_id: home.id})
    %{conn: log_in_user(conn, admin), admin: admin, other: other}
  end

  defp open_edit(conn, user) do
    {:ok, view, _html} = live(conn, "/users/#{user.id}")
    view |> element(@edit_link) |> render_click()
    view
  end

  defp reload(%User{id: id}) do
    Ash.get!(User, id, authorize?: false)
  end

  describe "the Edit affordance" do
    test "is offered on your own account", %{conn: conn, admin: admin} do
      {:ok, view, _html} = live(conn, "/users/#{admin.id}")

      assert has_element?(view, @edit_link)
    end

    test "is still offered on another user's account", %{conn: conn, other: other} do
      {:ok, view, _html} = live(conn, "/users/#{other.id}")

      assert has_element?(view, @edit_link)
    end
  end

  describe "the self-edit notice" do
    test "says the change applies at once and points at Settings → Security", %{
      conn: conn,
      admin: admin
    } do
      view = open_edit(conn, admin)

      assert has_element?(view, "#self-edit-email-notice")
      assert render(view) =~ "as soon as you save"

      assert has_element?(
               view,
               ~s|#self-edit-email-notice a[href="/settings?settings_tab=security"]|
             )
    end

    test "is absent when editing somebody else", %{conn: conn, other: other} do
      view = open_edit(conn, other)

      refute has_element?(view, "#self-edit-email-notice")
    end
  end

  describe "the admin-alias notice" do
    test "warns while the account is still on the seeded address", %{admin: admin} do
      # `admin` is accepted only while the resolved super admin is still on
      # the seeded address, so put this account on it and make it the oldest
      # enabled super admin by disabling the one created in setup.
      seeded =
        create_user(%{
          email: AlterneraProxy.Admin.seeded_email(),
          is_super_admin: true
        })

      Ash.update!(admin, %{disabled: true}, action: :update_admin_status, authorize?: false)

      # Signed in as the still-enabled seeded admin, viewing itself.
      conn = log_in_user(build_conn(), seeded)
      view = open_edit(conn, seeded)

      assert has_element?(view, "#admin-alias-notice")
      assert render(view) =~ "stops"
    end

    test "is absent for an account on an ordinary address", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      refute has_element?(view, "#admin-alias-notice")
    end
  end

  describe "saving your own email" do
    test "applies immediately, with nothing to confirm", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      html =
        view
        |> form(@form, form: %{"email" => "new-admin@test.com", "name" => "Ops"})
        |> render_submit()

      assert to_string(reload(admin).email) == "new-admin@test.com"
      assert html =~ "new-admin@test.com"
    end

    test "is stored trimmed", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      view
      |> form(@form, form: %{"email" => "  padded@test.com  "})
      |> render_submit()

      assert to_string(reload(admin).email) == "padded@test.com"
    end

    test "refreshes the signed-in user, not just the page's record", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      view
      |> form(@form, form: %{"email" => "renamed@test.com", "timezone" => "Europe/Stockholm"})
      |> render_submit()

      # Asserted on the assign rather than on the rendered page: nothing in
      # the layout prints your own address today, so a rendered-HTML check
      # would pass with a stale @current_user. Other pages read
      # @current_user.timezone to format every timestamp they show, and the
      # navbar is one component away from showing the address.
      assigns = :sys.get_state(view.pid).socket.assigns

      assert to_string(assigns.current_user.email) == "renamed@test.com"
      assert assigns.current_user.timezone == "Europe/Stockholm"
    end

    test "leaves the signed-in user alone when editing somebody else", %{
      conn: conn,
      admin: admin,
      other: other
    } do
      view = open_edit(conn, other)

      view
      |> form(@form, form: %{"email" => "someone-else@test.com"})
      |> render_submit()

      assigns = :sys.get_state(view.pid).socket.assigns

      assert to_string(assigns.current_user.email) == to_string(admin.email)
    end
  end

  describe "refusals" do
    test "a blank address is refused", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      html =
        view
        |> form(@form, form: %{"email" => "   "})
        |> render_submit()

      assert html =~ "can&#39;t be blank"
      assert to_string(reload(admin).email) == to_string(admin.email)
    end

    test "an address with no @ is refused", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      html =
        view
        |> form(@form, form: %{"email" => "nowhere"})
        |> render_submit()

      assert html =~ "must contain @"
      assert to_string(reload(admin).email) == to_string(admin.email)
    end

    test "an address carrying a control character is refused", %{conn: conn, admin: admin} do
      view = open_edit(conn, admin)

      html =
        view
        |> form(@form, form: %{"email" => "x@y.com\r\nBcc: someone@else.com"})
        |> render_submit()

      assert html =~ "must not contain spaces or control characters"
      assert to_string(reload(admin).email) == to_string(admin.email)
    end

    test "an address already belonging to another account is refused", %{
      conn: conn,
      admin: admin,
      other: other
    } do
      view = open_edit(conn, admin)

      html =
        view
        |> form(@form, form: %{"email" => to_string(other.email)})
        |> render_submit()

      assert html =~ "already in use"
      assert to_string(reload(admin).email) == to_string(admin.email)
    end
  end
end
