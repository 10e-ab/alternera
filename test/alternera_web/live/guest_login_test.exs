defmodule AlterneraWeb.GuestLoginTest do
  @moduledoc """
  A guest's login (plan 072 phase 9): the admin invites a person from
  their page, the invitation is mailed, the guest opens it and comes in to
  their own Home; member pages send a guest there; a link by mail goes
  only to a guest who signs in with one; the admin signs a guest out
  everywhere and takes the login away.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.SystemActor
  alias AshAuthentication.Jwt
  alias AshAuthentication.Strategy.MagicLink

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})
    {:ok, pay} = Systems.create(tenant.id, admin, %{key: "payments", name: "Payments"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        email: "sam.cole#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, _} = People.set_part(sam, pay, admin, :is_told)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    drain()

    %{
      conn: conn,
      admin_conn: log_in_user(conn, admin),
      tenant: tenant,
      admin: admin,
      erp: erp,
      sam: sam
    }
  end

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp invite!(ctx, params \\ %{}) do
    {:ok, login} =
      Guests.invite(ctx.sam, ctx.admin, Map.merge(%{"email" => ctx.sam.email}, params))

    assert_receive {:email, mail}
    [_, token] = Regex.run(~r{/welcome/([A-Za-z0-9_.-]+)}, mail.text_body)
    {login, token, mail}
  end

  test "the invitation is drafted from the person's parts" do
    person = %{
      name: "Sam Cole",
      roles: [
        %{part: :decides, external_system: %{name: "ERP"}},
        %{part: :is_told, external_system: %{name: "Payments"}}
      ]
    }

    draft = Guests.draft(struct(Alternera.Landscape.Person, person), %{name: "Tom Baker"})
    assert draft.subject == "Tom Baker has given you a view of ERP"
    assert draft.text =~ "Hi Sam, you decide about ERP, so I have given you a view of it"
    assert draft.finds == ["ERP, which you decide about", "Payments, which you are told about"]
  end

  test "the admin invites from the person's page; the mail goes out and the person is invited",
       ctx do
    {:ok, view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")

    view |> element("#person-open-invite") |> render_click()
    assert has_element?(view, "#person-invite-form")
    assert render(view) =~ "Hi Sam, you decide about ERP"

    view
    |> form("#person-invite-form", invite: %{email: ctx.sam.email, sign_in_with: "link"})
    |> render_submit()

    assert_receive {:email, mail}
    assert mail.subject == "Tom Baker has given you a view of ERP"
    assert mail.text_body =~ "/welcome/"
    assert has_element?(view, "#person-invited", "not opened yet")
    assert has_element?(view, "#person-access", "Invited")

    view |> element("#person-see-mail") |> render_click()
    assert has_element?(view, "#person-mail-preview", "Hi Sam")
  end

  test "the guest opens the invitation, chooses a password and comes in to their Home", ctx do
    {_login, token, _mail} = invite!(ctx)

    {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
    assert has_element?(view, "#welcome", "Welcome, Sam")
    assert has_element?(view, "#welcome", "Tom Baker invited you")

    view |> form("#welcome-form", welcome: %{sign_in_with: "password"}) |> render_change()

    view
    |> form("#welcome-form",
      welcome: %{
        name: "Sam Cole",
        sign_in_with: "password",
        password: "a good password",
        password_confirmation: "a good password",
        sent_summary: "true"
      }
    )
    |> render_submit()

    assert has_element?(view, "#welcome-sign-in[phx-trigger-action]")

    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    assert login.opened_at
    assert login.sign_in_with == :password
    assert is_nil(login.invitation_jti)
    assert {:ok, %{sent_summary: true} = sam} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    assert People.access(ctx.tenant.id, [sam]) == %{sam.id => :guest}

    # The same link does not open it twice.
    {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
    assert has_element?(view, "#welcome", "This invitation does not work")

    {:ok, user} = Ash.get(User, login.user_id, actor: SystemActor.new())
    guest_conn = log_in_user(ctx.conn, user)

    {:ok, home, _html} = live(guest_conn, "/guest")
    assert has_element?(home, "#guest-home-title", "Sam")
    assert has_element?(home, "#guest-system-#{ctx.erp.id}", "You decide about it")
    assert has_element?(home, "#guest-tour")
    home |> element("#guest-tour-done") |> render_click()
    refute has_element?(home, "#guest-tour")

    # Member pages send a guest to their own.
    assert {:error, {:redirect, %{to: "/guest"}}} = live(guest_conn, "/monitor")
    assert {:error, {:redirect, %{to: "/guest"}}} = live(guest_conn, "/people")
  end

  test "the invitation is an AshAuthentication token: opening it uses nothing, signing in uses it once",
       ctx do
    {login, token, _mail} = invite!(ctx)
    assert {:ok, %{"act" => "sign_in_with_invitation", "jti" => jti}} = Jwt.peek(token)
    assert login.invitation_jti == jti

    # A mail scanner opening the link twice changes nothing.
    {:ok, _view, _html} = live(ctx.conn, "/welcome/#{token}")
    {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
    assert has_element?(view, "#welcome", "Welcome, Sam")

    # A link by mail's token is not an invitation, nor the other way round.
    {:ok, user} = Ash.get(User, login.user_id, actor: SystemActor.new())
    link = AshAuthentication.Info.strategy!(User, :magic_link)
    {:ok, link_token} = MagicLink.request_token_for(link, user)
    assert {:error, :not_found} = GuestLogins.by_invitation(link_token)

    assert redirected_to(post(ctx.conn, "/auth/user/magic_link", %{"token" => token})) =~
             "/sign-in"

    {:ok, _user} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    signed_in = post(ctx.conn, "/auth/user/invitation", %{"token" => token})
    assert redirected_to(signed_in) == "/guest"
    assert get_session(signed_in, "user_token")

    # Used once: the same token signs nobody in again.
    again = post(ctx.conn, "/auth/user/invitation", %{"token" => token})
    assert redirected_to(again) == "/sign-in?link=expired"
    refute get_session(again, "user_token")
  end

  test "sending again or withdrawing revokes the link sent before", ctx do
    {login, first, _mail} = invite!(ctx)
    {:ok, login} = Guests.send_again(ctx.sam, login, ctx.admin)
    assert_receive {:email, mail}
    [_, second] = Regex.run(~r{/welcome/([A-Za-z0-9_.-]+)}, mail.text_body)

    assert {:error, :not_found} = GuestLogins.by_invitation(first)
    refute redirected_to(post(ctx.conn, "/auth/user/invitation", %{"token" => first})) == "/guest"
    assert {:ok, _} = GuestLogins.by_invitation(second)

    :ok = GuestLogins.take_away(login, ctx.admin)
    assert {:error, :not_found} = GuestLogins.by_invitation(second)

    refute get_session(
             post(ctx.conn, "/auth/user/invitation", %{"token" => second}),
             "user_token"
           )
  end

  test "asking for an invitation through the request route sends nothing", ctx do
    {_login, _token, _mail} = invite!(ctx)
    post(ctx.conn, "/auth/user/invitation/request", %{"user" => %{"email" => ctx.sam.email}})
    refute_receive {:email, _}
  end

  test "a guest who signs in with a link has no password", ctx do
    {login, _token, _mail} = invite!(ctx)
    {:ok, user} = Ash.get(User, login.user_id, actor: SystemActor.new())
    assert is_nil(user.hashed_password)
  end

  test "a link by mail goes only to a guest who signs in with one, not twice at once", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    assert GuestLogins.link_allowed?(user)
    refute GuestLogins.link_allowed?(user)

    refute GuestLogins.link_allowed?(ctx.admin)
  end

  test "a member's address is not invited as a guest", ctx do
    {:error, message} =
      Guests.invite(ctx.sam, ctx.admin, %{"email" => to_string(ctx.admin.email)})

    assert message =~ "already logs in here as a member"
    assert is_nil(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id))
  end

  test "signing out everywhere and taking the login away", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    {:ok, view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")
    assert has_element?(view, "#person-guest", "Sam logs in · sees 2 systems")
    assert has_element?(view, "#person-login-log", "opened the invitation")

    view |> element("#person-sign-out-everywhere") |> render_click()
    assert has_element?(view, "#person-login-log", "signed out everywhere by Tom Baker")

    assert [%{role: :guest}] = GuestLogins.guest_memberships(user.id)

    view |> element("#person-take-login-away") |> render_click()
    assert has_element?(view, "#person-open-invite")
    assert is_nil(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id))
    assert GuestLogins.guest_memberships(user.id) == []

    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    assert user.disabled
    {:ok, sam} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    assert is_nil(sam.user_id)
    assert length(sam.roles) == 2
  end

  test "a guest of two tenants has two memberships and switches between them", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    other = create_tenant(%{name: "Northwind"})
    other_admin = create_user(%{current_tenant_id: other.id, name: "Ada Park"})
    {:ok, crm} = Systems.create(other.id, other_admin, %{key: "crm", name: "CRM"})
    {:ok, sam2} = People.create(other.id, other_admin, %{name: "Sam Cole", email: ctx.sam.email})
    {:ok, _} = People.set_part(sam2, crm, other_admin, :decides)
    {:ok, sam2} = People.get(other.id, other_admin, sam2.id)
    drain()
    {:ok, _} = Guests.invite(sam2, other_admin, %{"email" => ctx.sam.email})
    assert_receive {:email, %{text_body: body} = mail} when is_binary(body)
    [_, token2] = Regex.run(~r{/welcome/([A-Za-z0-9_.-]+)}, mail.text_body)
    {:ok, login2} = GuestLogins.by_invitation(token2)
    {:ok, same} = GuestLogins.accept(login2, %{"sign_in_with" => "link"})
    assert same.id == user.id

    assert GuestLogins.guest_memberships(user.id) |> Enum.map(& &1.tenant_id) |> Enum.sort() ==
             Enum.sort([ctx.tenant.id, other.id])

    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    conn = log_in_user(build_conn(), user)

    {:ok, view, _html} = live(conn, "/guest")
    assert has_element?(view, "#guest-tenant-#{other.id}")
    assert has_element?(view, "#guest-tenant-#{ctx.tenant.id}[aria-current]")
    assert has_element?(view, "a[href='/guest/systems/erp']")

    {:ok, view, _html} = live(conn, "/guest?tenant=#{other.id}")
    assert has_element?(view, "#guest-tenant-#{other.id}[aria-current]")
    assert has_element?(view, "a[href='/guest/systems/crm']")
    refute has_element?(view, "a[href='/guest/systems/erp']")

    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    assert user.current_tenant_id == other.id
  end

  test "a sign-in link that has run out has its own page", ctx do
    conn = get(ctx.conn, "/sign-in?link=expired")
    assert html_response(conn, 200) =~ "This link has run out"
  end
end
