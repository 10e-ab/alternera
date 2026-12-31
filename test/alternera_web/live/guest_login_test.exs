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

  alias Alternera.Accounts.{GuestLogin, GuestLogins, SignInThrottle, User}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.{SystemActor, SystemSettings}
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
        summary: "false"
      }
    )
    |> render_submit()

    assert has_element?(view, "#welcome-sign-in[phx-trigger-action]")

    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    assert login.opened_at
    assert login.sign_in_with == :password
    # Still the current invitation until its token signs the guest in, so
    # it can be withdrawn until then.
    assert login.invitation_jti
    # No morning summary: what would go in it is not mailed; the rest stays.
    assert {:ok, %{mail_conversation: :off, mail_alert_told: :off, mail_waiting: :at_once} = sam} =
             People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)

    assert People.access(ctx.tenant.id, [sam]) == %{sam.id => :guest}

    # Setting the password revoked the invitation's token; the form posts
    # a new one.
    [new_token] =
      view
      |> element("#welcome-sign-in input[name=token]")
      |> render()
      |> then(&Regex.run(~r/value="([^"]+)"/, &1, capture: :all_but_first))

    refute new_token == token

    assert redirected_to(post(ctx.conn, "/auth/user/invitation", %{"token" => new_token})) ==
             "/guest"

    assert is_nil(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id).invitation_jti)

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

    {:ok, _user, fresh} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    # Accepting stops the token in the mail: a forwarded mail signs nobody in.
    refute get_session(post(ctx.conn, "/auth/user/invitation", %{"token" => token}), "user_token")

    signed_in = post(ctx.conn, "/auth/user/invitation", %{"token" => fresh})
    assert redirected_to(signed_in) == "/guest"
    assert get_session(signed_in, "user_token")

    # Used once: the same token signs nobody in again.
    again = post(ctx.conn, "/auth/user/invitation", %{"token" => fresh})
    assert redirected_to(again) == "/sign-in?link=expired"
    refute get_session(again, "user_token")

    # Had the login kept the jti (a failed write in `invitation_used/1`),
    # the token is still used up: AshAuthentication revoked it.
    {:ok, %{"jti" => fresh_jti}} = Jwt.peek(fresh)
    {:ok, opened} = Ash.get(GuestLogin, login.id, actor: SystemActor.new())
    assert opened.invitation_jti == nil

    {:ok, _stale} =
      opened
      |> Ash.Changeset.for_update(:update, %{invitation_jti: fresh_jti})
      |> Ash.update(actor: SystemActor.new())

    stale = post(ctx.conn, "/auth/user/invitation", %{"token" => fresh})
    refute get_session(stale, "user_token")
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

  describe "a welcome page left open" do
    defp go(view) do
      view |> form("#welcome-form", welcome: %{sign_in_with: "password"}) |> render_change()

      view
      |> form("#welcome-form",
        welcome: %{
          name: "Someone Else",
          sign_in_with: "password",
          password: "a good password",
          password_confirmation: "a good password"
        }
      )
      |> render_submit()
    end

    test "accepts nothing once the invitation was sent again", ctx do
      {login, token, _mail} = invite!(ctx)
      {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
      {:ok, _login} = Guests.send_again(ctx.sam, login, ctx.admin)

      go(view)

      assert has_element?(view, "#welcome-sign-in-link")
      refute has_element?(view, "#welcome-sign-in[phx-trigger-action]")
      refute GuestLogins.of_person(ctx.tenant.id, ctx.sam.id).opened_at
      {:ok, user} = Ash.get(User, login.user_id, authorize?: false)
      assert is_nil(user.hashed_password)
      assert {:ok, %{name: "Sam Cole"}} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    end

    test "accepts nothing once the invitation was withdrawn", ctx do
      {login, token, _mail} = invite!(ctx)
      {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
      :ok = GuestLogins.take_away(login, ctx.admin)

      go(view)

      assert has_element?(view, "#welcome-sign-in-link")
      {:ok, user} = Ash.get(User, login.user_id, authorize?: false)
      assert is_nil(user.hashed_password)
      assert {:ok, []} = GuestLogins.guest_memberships(user.id)
    end
  end

  test "disabling the tenant takes a guest off the page they have open", ctx do
    {login, _token, _mail} = invite!(ctx)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    {:ok, view, _html} = live(log_in_user(build_conn(), user), "/guest")

    Ash.update!(ctx.tenant, %{disabled: true}, action: :update, authorize?: false)

    assert_redirect(view, "/guest")

    assert :gone =
             AlterneraWeb.GuestAuth.current_person(%{
               assigns: %{current_user: user, tenant_id: ctx.tenant.id}
             })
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

  test "a link by mail goes only to a guest who signs in with one", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    assert GuestLogins.link_allowed?(user)
    refute GuestLogins.link_allowed?(ctx.admin)
  end

  test "asking for links is limited per account and per address, two at once included" do
    config = Keyword.merge(SignInThrottle.config(), enabled: true, link_ip_max: 3)
    ip = {198, 51, 100, System.unique_integer([:positive]) |> rem(250)}
    address = "limit#{System.unique_integer([:positive])}@example.com"

    results =
      1..5
      |> Enum.map(fn _ ->
        Task.async(fn -> SignInThrottle.link_request(ip, address, config) end)
      end)
      |> Enum.map(&Task.await/1)

    assert Enum.count(results, &(&1 == :ok)) == 1

    others = for n <- 1..4, do: SignInThrottle.link_request(ip, "#{n}-#{address}", config)
    assert others == [:ok, :ok, :throttled, :throttled]
  end

  test "someone asking for a guest's links elsewhere does not use up the guest's own" do
    config =
      Keyword.merge(SignInThrottle.config(),
        enabled: true,
        link_account_max: 2,
        link_account_total_max: 5
      )

    address = "own#{System.unique_integer([:positive])}@example.com"
    ip = fn n -> {203, 0, 113, n} end

    # Another address asks until its own share is spent.
    assert SignInThrottle.link_request(ip.(1), address, config) == :ok
    assert SignInThrottle.link_request(ip.(1), address, config) == :throttled

    # The guest's own address is not held back by that.
    assert SignInThrottle.link_request(ip.(2), address, config) == :ok

    # The total from every address still stops a flood of mail.
    for n <- 3..5, do: assert(SignInThrottle.link_request(ip.(n), address, config) == :ok)
    assert SignInThrottle.link_request(ip.(6), address, config) == :throttled
  end

  test "strangers who spend an account's total cannot lock the guest out where they signed in" do
    config =
      Keyword.merge(SignInThrottle.config(),
        enabled: true,
        link_account_max: 1,
        link_account_total_max: 3
      )

    address = "known#{System.unique_integer([:positive])}@example.com"
    n = System.unique_integer([:positive]) |> rem(250)
    home = {192, 0, 2, n}
    stranger = fn m -> {198, 18, n, m} end

    # The guest signed in from home before.
    :ok = SignInThrottle.known_address(home, address, config)

    # Strangers spend the account's total from addresses of their own.
    for m <- 1..3, do: assert(SignInThrottle.link_request(stranger.(m), address, config) == :ok)
    assert SignInThrottle.link_request(stranger.(4), address, config) == :throttled

    # Home is not held back by the total, only by its own share.
    assert SignInThrottle.link_request(home, address, config) == :ok
    assert SignInThrottle.link_request(home, address, config) == :throttled
  end

  test "an IPv6 address counts by its /64, so walking through it does not multiply the limits" do
    config = Keyword.merge(SignInThrottle.config(), enabled: true, link_account_max: 1)
    address = "v6#{System.unique_integer([:positive])}@example.com"
    block = System.unique_integer([:positive]) |> rem(65_000)

    assert SignInThrottle.link_request({0x2001, 0xDB8, block, 1, 0, 0, 0, 1}, address, config) ==
             :ok

    assert SignInThrottle.link_request({0x2001, 0xDB8, block, 1, 9, 9, 9, 9}, address, config) ==
             :throttled

    assert SignInThrottle.link_request({0x2001, 0xDB8, block, 2, 0, 0, 0, 1}, address, config) ==
             :ok
  end

  test "the strategy's request route finds nobody: no mail and no token row", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    subject = "user?id=#{user.id}"
    before = link_tokens(subject)

    post(ctx.conn, "/auth/user/magic_link/request", %{"user" => %{"email" => ctx.sam.email}})
    refute_receive {:email, _}
    assert link_tokens(subject) == before

    admin_subject = "user?id=#{ctx.admin.id}"
    post(ctx.conn, "/auth/user/magic_link/request", %{"user" => %{"email" => ctx.admin.email}})
    assert link_tokens(admin_subject) == 0
  end

  test "a guest who signs in with a link is sent one when the sign-in page asks", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    strategy = AshAuthentication.Info.strategy!(User, :magic_link)
    subject = "user?id=#{user.id}"
    before = link_tokens(subject)

    AshAuthentication.Strategy.action(strategy, :request, %{"email" => ctx.sam.email},
      context: %{alternera_link_request: true}
    )

    assert_receive {:email, %{subject: "Your link to sign in to Alternera"}}
    assert link_tokens(subject) == before + 1
  end

  test "the sign-in page's link form sends a guest who signs in with a link their link", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    drain()
    subject = "user?id=#{user.id}"
    before = link_tokens(subject)

    {:ok, view, _html} = live(build_conn(), "/sign-in")

    view
    |> form("#sign-in-form", user: %{email: ctx.sam.email})
    |> render_submit(%{"way" => "link"})

    assert render(view) =~ "one is on its way"

    # Asked in the background, through the strategy's request action.
    assert_receive {:email, %{subject: "Your link to sign in to Alternera"} = mail}, 2_000
    assert mail.text_body =~ "/sign-in/link/"
    assert link_tokens(subject) == before + 1

    # An address with no link login is answered the same, and sent nothing.
    {:ok, view, _html} = live(build_conn(), "/sign-in")

    view
    |> form("#sign-in-form", user: %{email: ctx.admin.email})
    |> render_submit(%{"way" => "link"})

    assert render(view) =~ "one is on its way"
    refute_receive {:email, _}, 200
  end

  test "an accepted invitation is never opened again, not even by the welcome page's own token",
       ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, welcome_token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    # Between "Go to my view" and the sign-in, the login holds the welcome
    # page's token: it does not open the page again, nor does the mailed one.
    assert GuestLogins.by_invitation(welcome_token) == {:error, :not_found}
    assert GuestLogins.by_invitation(token) == {:error, :not_found}
    {:ok, view, _html} = live(ctx.conn, "/welcome/#{welcome_token}")
    assert has_element?(view, "#welcome", "This invitation does not work")

    # Nor is it accepted again, from the struct read before or after.
    opened = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    refute GuestLogins.first_way_in?(opened)

    password = %{
      "sign_in_with" => "password",
      "password" => "a password set twice",
      "password_confirmation" => "a password set twice"
    }

    assert {:error, _} = GuestLogins.accept(opened, password)
    assert {:error, _} = GuestLogins.accept(login, password)
    assert {:error, _} = GuestLogins.accept_signed_in(opened, user)

    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    assert is_nil(user.hashed_password)
    assert GuestLogins.of_person(ctx.tenant.id, ctx.sam.id).sign_in_with == :link

    # The welcome page's token still signs the guest in, once.
    assert redirected_to(post(ctx.conn, "/auth/user/invitation", %{"token" => welcome_token})) ==
             "/guest"
  end

  test "no sign-in link is made while mail is on: the guest asks for their own", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, _user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)

    assert {:error, message} = GuestLogins.sign_in_link(login, ctx.admin)
    assert message =~ "Mail is set up"

    refute Enum.any?(
             GuestLogins.of_person(ctx.tenant.id, ctx.sam.id).events,
             &(&1["what"] =~ "sign-in link")
           )
  end

  test "a login taken away stays off when its new invitation cannot be mailed", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    :ok = GuestLogins.take_away(login, ctx.admin)

    {:ok, %{disabled: true, guest_disabled: true}} =
      Ash.get(User, user.id, actor: SystemActor.new())

    # Mail is on but cannot go out: a relay that wants a password it lacks.
    SystemSettings.put_test_override(:email, %{
      enabled: true,
      relay: "smtp.example.com",
      auth: :password,
      username: "mailer",
      password: nil,
      sender_name: "Alternera",
      sender_address: "noreply@example.com"
    })

    on_exit(fn -> SystemSettings.delete_test_override(:email) end)

    assert {:error, message} = Guests.invite(ctx.sam, ctx.admin, %{"email" => ctx.sam.email})
    assert message =~ "the mail did not go out"
    assert is_nil(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id))
    assert {:ok, %{disabled: true}} = Ash.get(User, user.id, actor: SystemActor.new())

    SystemSettings.delete_test_override(:email)
    {_login, _token, _mail} = invite!(ctx)
    assert {:ok, %{disabled: false}} = Ash.get(User, user.id, actor: SystemActor.new())
  end

  test "a part taken away while the guest's page is open makes the page read it again", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
    guest_conn = log_in_user(ctx.conn, user)

    {:ok, home, _html} = live(guest_conn, "/guest")
    assert has_element?(home, "#guest-system-#{ctx.erp.id}")

    {:ok, nil} = People.set_part(ctx.sam, ctx.erp, ctx.admin, nil)
    {path, flash} = assert_redirect(home)
    assert path == "/guest"
    assert flash["info"] =~ "What you can see here changed"

    {:ok, home, _html} = live(guest_conn, path)
    refute has_element?(home, "#guest-system-#{ctx.erp.id}")
  end

  describe "a read that fails refuses, never lets a guest through" do
    # An id no read can cast makes every read of it fail, as a lost
    # database would: each question must answer as a refusal.
    setup do
      %{broken: %User{id: "not-a-uuid", is_super_admin: false, made_for_guest: true}}
    end

    test "guest_memberships/1 says it failed", ctx do
      assert {:error, message} = GuestLogins.guest_memberships(ctx.broken.id)
      assert message =~ "could not be read"
    end

    test "guest_only?/1 answers yes: the API and member pages refuse", ctx do
      assert GuestLogins.guest_only?(ctx.broken)
    end

    test "only_here?/2 answers no: the admin may not end their sessions or turn them off",
         ctx do
      {login, _token, _mail} = invite!(ctx)
      refute GuestLogins.only_here?(ctx.broken, %{login | user_id: ctx.broken.id})
    end

    test "first_way_in?/1 answers no: the welcome page sets no password", ctx do
      {login, _token, _mail} = invite!(ctx)
      refute GuestLogins.first_way_in?(%{login | user_id: ctx.broken.id})
    end

    # An error page (503), not a redirect: sign-in sends a signed-in user
    # back here, so a redirect would loop while the database is down.
    test "the guest pages let nobody in, with an error page rather than a loop", ctx do
      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}, current_user: ctx.broken}
      }

      error =
        assert_raise AlterneraWeb.AccessUnreadableError, fn ->
          AlterneraWeb.GuestAuth.on_mount(:guest_required, %{}, %{}, socket)
        end

      assert error.message =~ "could not be read"
      assert Plug.Exception.status(error) == 503
    end
  end

  test "a guest who signs in with a password is made no link token", ctx do
    {_login, token, _mail} = invite!(ctx, %{"sign_in_with" => "password"})
    {:ok, login} = GuestLogins.by_invitation(token)

    {:ok, user, _token} =
      GuestLogins.accept(login, %{
        "sign_in_with" => "password",
        "password" => "a fine password",
        "password_confirmation" => "a fine password"
      })

    strategy = AshAuthentication.Info.strategy!(User, :magic_link)
    subject = "user?id=#{user.id}"
    before = link_tokens(subject)

    AshAuthentication.Strategy.action(strategy, :request, %{"email" => ctx.sam.email},
      context: %{alternera_link_request: true}
    )

    refute_receive {:email, _}
    assert link_tokens(subject) == before
  end

  defp link_tokens(subject) do
    require Ash.Query

    Alternera.Accounts.Token
    |> Ash.Query.filter(subject == ^subject and purpose == "magic_link")
    |> Ash.count!(authorize?: false)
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
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

    {:ok, view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")
    assert has_element?(view, "#person-guest", "Sam logs in · sees 2 systems")
    assert has_element?(view, "#person-login-log", "opened the invitation")

    view |> element("#person-sign-out-everywhere") |> render_click()
    assert has_element?(view, "#person-login-log", "signed out everywhere by Tom Baker")

    assert {:ok, [%{role: :guest}]} = GuestLogins.guest_memberships(user.id)

    view |> element("#person-take-login-away") |> render_click()
    assert has_element?(view, "#person-open-invite")
    assert is_nil(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id))
    assert GuestLogins.guest_memberships(user.id) == {:ok, []}

    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    assert user.disabled
    {:ok, sam} = People.get(ctx.tenant.id, ctx.admin, ctx.sam.id)
    assert is_nil(sam.user_id)
    assert length(sam.roles) == 2
  end

  test "a guest of two tenants has two memberships and switches between them", ctx do
    {_login, token, _mail} = invite!(ctx)
    {:ok, login} = GuestLogins.by_invitation(token)
    {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})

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

    # Sam can already sign in: the second invitation is accepted signed in
    # as Sam, and its link alone changes nothing.
    assert {:error, _} = GuestLogins.accept(login2, %{"sign_in_with" => "password"})
    {:ok, user} = Ash.get(User, user.id, actor: SystemActor.new())
    :ok = GuestLogins.accept_signed_in(login2, user)

    {:ok, rows} = GuestLogins.guest_memberships(user.id)

    assert rows |> Enum.map(& &1.tenant_id) |> Enum.sort() ==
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
    assert user.guest_tenant_id == other.id
    assert is_nil(user.current_tenant_id)
  end

  describe "a tenant admin changes only what belongs to their tenant" do
    # Sam is invited at an address that already has a user: `user`.
    defp invite_existing!(ctx, user) do
      {:ok, sam} = People.update(ctx.sam, ctx.admin, %{email: to_string(user.email)})
      drain()
      {:ok, login} = Guests.invite(sam, ctx.admin, %{"email" => to_string(user.email)})
      assert_receive {:email, mail}
      [_, token] = Regex.run(~r{/welcome/([A-Za-z0-9_.-]+)}, mail.text_body)
      {login, token}
    end

    defp reload(user), do: Ash.get!(User, user.id, actor: SystemActor.new())

    test "a user once made for a guest who is now a member is not opened by a link", ctx do
      {login, _token, _mail} = invite!(ctx)
      {:ok, _user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
      :ok = Guests.take_away(ctx.sam, login, ctx.admin)
      user = reload(%User{id: login.user_id})
      assert user.made_for_guest

      create_membership(user, create_tenant(%{name: "Riverbank"}))
      {login, token} = invite_existing!(ctx, user)

      refute GuestLogins.first_way_in?(login)

      assert {:error, _} =
               GuestLogins.accept(login, %{
                 "sign_in_with" => "password",
                 "password" => "taken over!!",
                 "password_confirmation" => "taken over!!"
               })

      {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
      assert has_element?(view, "#welcome-own-login")
    end

    test "an account the installation turned off is not turned on by an invitation", ctx do
      user = create_user()

      {:ok, _} =
        user
        |> Ash.Changeset.for_update(:update_admin_status, %{disabled: true})
        |> Ash.update(actor: SystemActor.new())

      {:ok, sam} = People.update(ctx.sam, ctx.admin, %{email: to_string(user.email)})
      {:error, message} = Guests.invite(sam, ctx.admin, %{"email" => to_string(user.email)})
      assert message =~ "the installation turned off"
      assert reload(user).disabled
    end

    test "a guest turned off by taking the login away is turned on by a new invitation", ctx do
      {_login, token, _mail} = invite!(ctx)
      {:ok, login} = GuestLogins.by_invitation(token)
      {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
      :ok = GuestLogins.take_away(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id), ctx.admin)
      assert %{disabled: true, guest_disabled: true} = reload(user)

      {_login, _token, _mail} = invite!(ctx)
      assert %{disabled: false, guest_disabled: false} = reload(user)
    end

    test "withdrawing an invitation leaves an account of its own on", ctx do
      user = create_user()
      {login, _token} = invite_existing!(ctx, user)
      :ok = GuestLogins.take_away(login, ctx.admin)
      refute reload(user).disabled
    end

    test "a member of another tenant keeps their sessions; their guest pages here close", ctx do
      other = create_tenant(%{name: "Northwind"})
      user = create_user(%{current_tenant_id: other.id})
      {login, token} = invite_existing!(ctx, user)
      member_conn = log_in_user(build_conn(), user)

      # The link alone neither signs in nor sets a password.
      assert {:error, _} =
               GuestLogins.accept(login, %{
                 "sign_in_with" => "password",
                 "password" => "taken over!!",
                 "password_confirmation" => "taken over!!"
               })

      refute get_session(
               post(ctx.conn, "/auth/user/invitation", %{"token" => token}),
               "user_token"
             )

      {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
      assert has_element?(view, "#welcome-own-login")
      refute has_element?(view, "#welcome-password")

      {:ok, view, _html} = live(member_conn, "/welcome/#{token}")
      view |> form("#welcome-form", welcome: %{alerts: "true"}) |> render_submit()
      assert_redirect(view, "/guest?tenant=#{ctx.tenant.id}")
      login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
      assert login.sign_in_with == :own
      assert is_nil(login.invitation_jti)

      sessions = GuestLogins.devices(user.id)
      assert sessions > 0
      assert {:error, message} = GuestLogins.sign_out_everywhere(login, ctx.admin)
      assert message =~ "also logs in elsewhere"

      # The person page offers neither, and its warning says what happens.
      {:ok, person_view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")
      refute has_element?(person_view, "#person-sign-out-everywhere")
      refute has_element?(person_view, "#person-sign-in-link")

      assert person_view |> element("#person-take-login-away") |> render() =~
               "Their own login elsewhere stays"

      {:ok, guest_view, _html} = live(member_conn, "/guest?tenant=#{ctx.tenant.id}")
      :ok = GuestLogins.take_away(login, ctx.admin)
      assert_redirect(guest_view, "/guest")

      assert GuestLogins.devices(user.id) == sessions
      refute reload(user).disabled
      {:ok, _view, _html} = live(member_conn, "/monitor")
    end

    test "an invitation signs in only once accepted, and not after it was withdrawn", ctx do
      {login, token, _mail} = invite!(ctx)

      refute get_session(
               post(ctx.conn, "/auth/user/invitation", %{"token" => token}),
               "user_token"
             )

      {:ok, _user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
      :ok = GuestLogins.take_away(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id), ctx.admin)

      refute get_session(
               post(ctx.conn, "/auth/user/invitation", %{"token" => token}),
               "user_token"
             )
    end

    test "a link by mail does not sign in a user who was turned off", ctx do
      {_login, token, _mail} = invite!(ctx)
      {:ok, login} = GuestLogins.by_invitation(token)
      {:ok, user, _token} = GuestLogins.accept(login, %{"sign_in_with" => "link"})
      link = AshAuthentication.Info.strategy!(User, :magic_link)
      {:ok, link_token} = MagicLink.request_token_for(link, user)

      {:ok, _} =
        user
        |> Ash.Changeset.for_update(:update_admin_status, %{disabled: true})
        |> Ash.update(actor: SystemActor.new())

      refute get_session(
               post(ctx.conn, "/auth/user/magic_link", %{"token" => link_token}),
               "user_token"
             )
    end
  end

  describe "without mail" do
    setup do
      SystemSettings.put_test_override(:email, %{enabled: false})
      on_exit(fn -> SystemSettings.delete_test_override(:email) end)
    end

    test "an invitation offers a password only and gives the admin its address", ctx do
      assert {:error, message} =
               Guests.invite(ctx.sam, ctx.admin, %{
                 "email" => ctx.sam.email,
                 "sign_in_with" => "link"
               })

      assert message =~ "Mail is not set up"

      assert {:ok, login, url} =
               Guests.invite(ctx.sam, ctx.admin, %{
                 "email" => ctx.sam.email,
                 "sign_in_with" => "password"
               })

      refute_received {:email, _}
      assert login.sign_in_with == :password
      # The events say who was handed the link.
      assert [%{"what" => what}] = login.events
      assert what =~ "not mailed: its link was given to"
      [_, token] = Regex.run(~r{/welcome/([A-Za-z0-9_.-]+)$}, url)
      {:ok, view, _html} = live(ctx.conn, "/welcome/#{token}")
      assert has_element?(view, "#welcome", "Welcome, Sam")

      assert {:ok, again_login, again} = Guests.send_again(ctx.sam, login, ctx.admin)
      refute again == url
      assert Enum.any?(again_login.events, &(&1["what"] =~ "sent again, not mailed"))
    end

    # Without mail the admin holds the invitation, and so may be who chose
    # the password of an account for someone else's address.
    test "a password chosen from it does not survive the user becoming a member", ctx do
      {:ok, login, _url} =
        Guests.invite(ctx.sam, ctx.admin, %{
          "email" => ctx.sam.email,
          "sign_in_with" => "password"
        })

      {:ok, user, _token} =
        GuestLogins.accept(login, %{
          "sign_in_with" => "password",
          "password" => "the admin knows it",
          "password_confirmation" => "the admin knows it"
        })

      {:ok, session, _claims} = Jwt.token_for_user(user, %{}, [])

      create_membership(user, create_tenant(%{name: "Riverbank"}))

      {:ok, user} = Ash.get(User, user.id, authorize?: false)
      assert is_nil(user.hashed_password)
      refute match?({:ok, _, _}, Jwt.verify(session, User))

      # A password set for them after that stays when they join another tenant.
      user =
        user
        |> Ash.Changeset.for_update(:set_guest_password, %{
          password: "their own now",
          password_confirmation: "their own now"
        })
        |> Ash.update!(authorize?: false)

      create_membership(user, create_tenant(%{name: "Hillside"}))
      {:ok, user} = Ash.get(User, user.id, authorize?: false)
      assert user.hashed_password
    end

    test "nor the user becoming a super admin", ctx do
      {:ok, login, _url} =
        Guests.invite(ctx.sam, ctx.admin, %{
          "email" => ctx.sam.email,
          "sign_in_with" => "password"
        })

      {:ok, user, _token} =
        GuestLogins.accept(login, %{
          "sign_in_with" => "password",
          "password" => "the admin knows it",
          "password_confirmation" => "the admin knows it"
        })

      user =
        Ash.update!(user, %{is_super_admin: true},
          action: :update_admin_status,
          authorize?: false
        )

      assert is_nil(user.hashed_password)
    end

    test "an invitation made for a link while mail worked is renewed with a password", ctx do
      SystemSettings.delete_test_override(:email)
      {login, _token, _mail} = invite!(ctx)
      assert login.sign_in_with == :link
      SystemSettings.put_test_override(:email, %{enabled: false})

      assert {:ok, renewed, url} = Guests.send_again(ctx.sam, login, ctx.admin)
      assert renewed.sign_in_with == :password
      assert url =~ "/welcome/"
      refute_received {:email, _}
    end

    test "the person page offers no link by mail and shows the invitation once", ctx do
      {:ok, view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")
      view |> element("#person-open-invite") |> render_click()
      assert has_element?(view, "#person-invite-no-mail")
      refute has_element?(view, "#person-invite-link")

      view
      |> form("#person-invite-form", invite: %{email: ctx.sam.email, sign_in_with: "password"})
      |> render_submit()

      assert has_element?(view, "#person-passed-on-url-code", "/welcome/")
      refute has_element?(view, "#person-see-mail")
      view |> element("#person-passed-on-done") |> render_click()
      refute has_element?(view, "#person-passed-on")
    end

    test "a guest who signs in with a link is given one by the admin, once", ctx do
      SystemSettings.delete_test_override(:email)
      {login, token, _mail} = invite!(ctx)
      SystemSettings.put_test_override(:email, %{enabled: false})

      assert {:error, message} = GuestLogins.sign_in_link(login, ctx.admin)
      assert message =~ "not opened yet"

      {:ok, opened} = GuestLogins.by_invitation(token)
      {:ok, _user, _token} = GuestLogins.accept(opened, %{"sign_in_with" => "link"})
      login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)

      other_admin = create_user(%{current_tenant_id: create_tenant().id})
      assert {:error, _} = GuestLogins.sign_in_link(login, other_admin)

      {:ok, view, _html} = live(ctx.admin_conn, "/people/#{ctx.sam.id}?tab=access")
      view |> element("#person-sign-in-link") |> render_click()
      url = view |> element("#person-passed-on-url-code") |> render()
      [_, link] = Regex.run(~r{/sign-in/link/([A-Za-z0-9_.-]+)}, url)

      conn = post(ctx.conn, "/auth/user/magic_link", %{"token" => link})
      assert get_session(conn, "user_token")

      refute get_session(
               post(build_conn(), "/auth/user/magic_link", %{"token" => link}),
               "user_token"
             )

      assert hd(GuestLogins.of_person(ctx.tenant.id, ctx.sam.id).events)["what"] =~
               "sign-in link made"
    end

    test "no sign-in link for someone who also logs in elsewhere", ctx do
      SystemSettings.delete_test_override(:email)
      other = create_tenant(%{name: "Northwind"})
      user = create_user(%{current_tenant_id: other.id})
      {:ok, sam} = People.update(ctx.sam, ctx.admin, %{email: to_string(user.email)})
      drain()
      {:ok, login} = Guests.invite(sam, ctx.admin, %{"email" => to_string(user.email)})
      :ok = GuestLogins.accept_signed_in(login, user)
      SystemSettings.put_test_override(:email, %{enabled: false})

      login = GuestLogins.of_person(ctx.tenant.id, sam.id)
      assert {:error, _message} = GuestLogins.sign_in_link(login, ctx.admin)
    end
  end

  test "a sign-in link that has run out has its own page", ctx do
    conn = get(ctx.conn, "/sign-in?link=expired")
    assert html_response(conn, 200) =~ "This link has run out"
  end
end
