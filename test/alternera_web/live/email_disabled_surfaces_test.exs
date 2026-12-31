defmodule AlterneraWeb.EmailDisabledSurfacesTest do
  @moduledoc """
  What the UI stops offering while the installation sends no email
  (`Alternera.SystemSettings.email_enabled?/0` false): confirmation
  status, resend and reset controls, invitations — and the self-service email
  change, which only a super admin keeps, applied at once instead of mailing
  a link.

  Each surface is checked both ways, so a regression that hides a control
  unconditionally fails too. The override is process-scoped (inherited by the
  LiveView through `$callers`), so this module stays `async: true`.
  """

  use AlterneraWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Swoosh.TestAssertions

  alias Alternera.Accounts.User
  alias Alternera.SystemSettings

  require Ash.Query

  @password "password123"

  defp email_off, do: SystemSettings.put_test_override(:email, %{enabled: false})

  defp email_on do
    SystemSettings.put_test_override(:email, %{
      enabled: true,
      relay: "smtp.example.com",
      sender_address: "proxy@example.com"
    })
  end

  defp unique, do: System.unique_integer([:positive])

  defp super_admin(tenant) do
    create_user(%{
      email: "email-off-admin-#{unique()}@test.com",
      is_super_admin: true,
      current_tenant_id: tenant.id
    })
  end

  # Mail sent while the fixtures were built (create_user/1 confirms by mail
  # when email is on) is not what these tests are about.
  defp flush_emails do
    receive do
      {:email, _} -> flush_emails()
    after
      0 -> :ok
    end
  end

  describe "Admin → Users" do
    setup %{conn: conn} do
      Alternera.Licensing.put_test_override(:pro, true)
      admin = super_admin(create_tenant())
      %{conn: log_in_user(conn, admin)}
    end

    test "has no Email Confirmed column while email is off", %{conn: conn} do
      email_off()
      {:ok, view, _html} = live(conn, "/admin?admin_tab=users")

      assert has_element?(view, "#admin-users-table")
      refute render(view) =~ "Email Confirmed"
    end

    test "keeps the column while email is on", %{conn: conn} do
      email_on()
      {:ok, view, _html} = live(conn, "/admin?admin_tab=users")

      assert render(view) =~ "Email Confirmed"
    end
  end

  describe "a user's page" do
    setup %{conn: conn} do
      Alternera.Licensing.put_test_override(:pro, true)
      admin = super_admin(create_tenant())
      other = create_user(%{email: "email-off-other-#{unique()}@test.com"})
      refute other.confirmed_at
      %{conn: log_in_user(conn, admin), other: other}
    end

    test "hides the confirmation status and both email actions while email is off",
         %{conn: conn, other: other} do
      email_off()
      {:ok, view, html} = live(conn, "/users/#{other.id}")

      refute html =~ "Email Confirmed"
      refute has_element?(view, "button[phx-click='resend_confirmation']")
      refute has_element?(view, "button[phx-click='send_password_reset']")
      assert has_element?(view, "button[phx-click='toggle_super_admin']")
    end

    test "a hand-made resend or reset event is refused and sends nothing",
         %{conn: conn, other: other} do
      email_off()
      {:ok, view, _html} = live(conn, "/users/#{other.id}")
      flush_emails()

      render_hook(view, "resend_confirmation", %{})
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "Email is off on this installation"

      render_hook(view, "send_password_reset", %{})
      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "Email is off on this installation"

      assert_no_email_sent()
    end

    test "offers them while email is on", %{conn: conn, other: other} do
      email_on()
      {:ok, view, html} = live(conn, "/users/#{other.id}")

      assert html =~ "Email Confirmed"
      assert has_element?(view, "button[phx-click='resend_confirmation']")
      assert has_element?(view, "button[phx-click='send_password_reset']")
    end
  end

  describe "Tenant Members" do
    setup %{conn: conn} do
      Alternera.Licensing.put_test_override(:pro, true)
      tenant = create_tenant()
      admin = super_admin(tenant)

      unconfirmed = create_user(%{email: "email-off-member-#{unique()}@test.com"})
      refute unconfirmed.confirmed_at
      create_membership(unconfirmed, tenant, "log_viewer")

      %{
        conn: log_in_user(conn, admin),
        path: "/tenants/#{tenant.id}?tenants_tab=members",
        tenant: tenant
      }
    end

    defp submit_add_member(view, email) do
      view |> element("button[phx-click='show_add_member_modal']") |> render_click()

      view
      |> form("#add-member-form", %{"email" => email, "role" => "log_viewer"})
      |> render_submit()
    end

    test "adding an unknown address is refused and creates no account while email is off",
         %{conn: conn, path: path} do
      email_off()
      {:ok, view, _html} = live(conn, path)
      flush_emails()

      invitee = "email-off-invitee-#{unique()}@test.com"
      submit_add_member(view, invitee)

      assert has_element?(view, "#add-member-error", "No account with that address was found")
      assert has_element?(view, "#add-member-error", "Admin → Users")
      assert has_element?(view, "#add-member-hint", "Only existing accounts can be added")

      assert User |> Ash.Query.filter(email == ^invitee) |> Ash.read!(authorize?: false) == []
      assert_no_email_sent()
    end

    test "email switched off after the tab mounted still refuses an unknown address",
         %{conn: conn, path: path} do
      email_on()
      {:ok, view, _html} = live(conn, path)
      email_off()
      flush_emails()

      invitee = "email-off-late-invitee-#{unique()}@test.com"
      submit_add_member(view, invitee)

      assert has_element?(view, "#add-member-error", "No account with that address was found")
      assert User |> Ash.Query.filter(email == ^invitee) |> Ash.read!(authorize?: false) == []
      assert_no_email_sent()
    end

    test "an existing account is still added while email is off", %{conn: conn, path: path} do
      email_off()
      existing = create_user(%{email: "email-off-existing-#{unique()}@test.com"})
      {:ok, view, _html} = live(conn, path)

      submit_add_member(view, to_string(existing.email))

      refute has_element?(view, "#add-member-error")
      assert render(view) =~ to_string(existing.email)
    end

    test "hides the Unverified marker and the resend control while email is off",
         %{conn: conn, path: path} do
      email_off()
      {:ok, view, html} = live(conn, path)

      refute html =~ "Unverified"
      refute has_element?(view, "button[phx-click='resend_invitation']")
    end

    test "shows both while email is on", %{conn: conn, path: path} do
      email_on()
      {:ok, view, html} = live(conn, path)

      assert html =~ "Unverified"
      assert has_element?(view, "button[phx-click='resend_invitation']")
    end
  end

  describe "Settings → Security, changing your email" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "email-off-self-#{unique()}@test.com",
          password: @password,
          current_tenant_id: tenant.id
        })

      %{conn: log_in_user(conn, user), user: user}
    end

    defp submit_email_change(view, new_email) do
      view
      |> form("#change-email-form", %{
        "email_form" => %{"email" => new_email, "current_password" => @password}
      })
      |> render_submit()
    end

    test "a super admin does it while email is off; everyone else is told whom to ask",
         %{conn: conn} do
      email_off()
      {:ok, view, _html} = live(conn, "/settings?settings_tab=email")

      assert has_element?(view, "#change-email-by-admin")
      refute has_element?(view, "#change-email-form")
    end

    test "a super admin's applies at once while email is off, and the page shows the new address" do
      user =
        create_user(%{
          email: "email-off-self-admin-#{unique()}@test.com",
          password: @password,
          is_super_admin: true,
          current_tenant_id: create_tenant().id
        })

      conn = log_in_user(build_conn(), user)
      email_off()
      {:ok, view, html} = live(conn, "/settings?settings_tab=email")
      flush_emails()

      refute html =~ "confirmation link"
      assert has_element?(view, "#change-email-submit-label", "Change Email Address")

      new_email = "email-off-new-#{unique()}@test.com"
      submit_email_change(view, new_email)

      assert_push_event(view, "notification", %{type: "success", message: message})
      assert message == "Email address changed to #{new_email}"

      assert has_element?(view, "#current-email-address", new_email)
      refute has_element?(view, "#email-change-pending-notice")
      # The parent LiveView took the new address too (navbar, other tabs).
      refute render(view) =~ to_string(user.email)

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert to_string(reloaded.email) == new_email
      assert_no_email_sent()
    end

    test "still mails a confirmation link while email is on", %{conn: conn, user: user} do
      email_on()
      {:ok, view, _html} = live(conn, "/settings?settings_tab=email")

      assert has_element?(view, "#change-email-submit-label", "Send Confirmation Link")

      new_email = "email-on-new-#{unique()}@test.com"
      submit_email_change(view, new_email)

      assert has_element?(view, "#email-change-pending-notice", new_email)
      assert has_element?(view, "#current-email-address", to_string(user.email))

      assert {:ok, reloaded} = Ash.get(User, user.id, authorize?: false)
      assert to_string(reloaded.email) == to_string(user.email)
    end
  end
end
