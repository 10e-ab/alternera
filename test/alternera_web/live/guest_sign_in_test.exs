defmodule AlterneraWeb.GuestSignInTest do
  @moduledoc """
  How a guest signs in (`GuestLive.SignIn`, screen 11): the guest switches
  between a link by mail and a password, changes their password, and signs
  out everywhere; each ends every session, this one included, and the
  login records it. Someone who had a login before the invitation keeps it.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.{GuestLogins, User}
  alias Alternera.Landscape.{Guests, People, Systems}
  alias Alternera.{SystemActor, SystemSettings}
  alias AshAuthentication.Jwt

  @password "a-guest-password-1"

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id, name: "Tom Baker"})
    {:ok, erp} = Systems.create(tenant.id, admin, %{key: "erp", name: "ERP"})

    {:ok, sam} =
      People.create(tenant.id, admin, %{
        name: "Sam Cole",
        email: "sam.cole#{System.unique_integer([:positive])}@example.com"
      })

    {:ok, _} = People.set_part(sam, erp, admin, :decides)
    {:ok, sam} = People.get(tenant.id, admin, sam.id)
    drain()

    %{conn: conn, tenant: tenant, admin: admin, sam: sam}
  end

  defp drain do
    receive do
      {:email, _} -> drain()
    after
      0 -> :ok
    end
  end

  # Sam opens the invitation, signing in the way given, and the page's
  # session is a stored AshAuthentication token, so its revoking shows.
  defp guest!(ctx, params) do
    # Without mail the invitation's address comes back too.
    :ok =
      Guests.invite(ctx.sam, ctx.admin, %{
        "email" => ctx.sam.email,
        "sign_in_with" => params["sign_in_with"]
      })
      |> elem(0)

    drain()
    login = GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)
    {:ok, user, _token} = GuestLogins.accept(login, params)
    user = reload(user)
    {:ok, token, _claims} = Jwt.token_for_user(user)

    conn =
      ctx.conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Plug.Conn.put_session("user_token", token)
      |> Plug.Conn.assign(:current_user, user)

    {user, conn, token}
  end

  defp reload(user), do: Ash.get!(User, user.id, actor: SystemActor.new())

  defp alive?(token), do: match?({:ok, _claims, _resource}, Jwt.verify(token, User))

  defp signs_in?(user, password) do
    User
    |> Ash.Query.for_read(
      :sign_in_with_password,
      %{email: to_string(user.email), password: password},
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %User{}} -> true
      _other -> false
    end
  end

  defp login_of(ctx), do: GuestLogins.of_person(ctx.tenant.id, ctx.sam.id)

  test "the menu leads to the page, which shows the address and who set it", ctx do
    {_user, conn, _token} = guest!(ctx, %{"sign_in_with" => "link"})
    {:ok, home, _html} = live(conn, "/guest")
    assert has_element?(home, "#guest-menu-sign-in[href='/guest/sign-in']")

    {:ok, view, _html} = live(conn, "/guest/sign-in")
    assert has_element?(view, "#guest-sign-in-lede", ctx.sam.email)
    assert has_element?(view, "#guest-sign-in-lede", "set by Tom Baker")
    assert has_element?(view, "#guest-way-link[checked]")
    assert has_element?(view, "#guest-way-now", "with a link by mail")
    assert has_element?(view, "#guest-sessions", "Signed in on one browser.")
  end

  test "a link guest chooses a password: it works, and every session ends", ctx do
    {user, conn, token} = guest!(ctx, %{"sign_in_with" => "link"})
    {:ok, view, _html} = live(conn, "/guest/sign-in")

    view |> form("#guest-way-pick", %{"way" => "password"}) |> render_change()

    assert {:error, {:redirect, %{to: "/sign-in"}}} =
             view
             |> form("#guest-use-password", %{
               "password" => %{"password" => @password, "password_confirmation" => @password}
             })
             |> render_submit()

    refute alive?(token)
    assert signs_in?(user, @password)
    assert_receive {:email, %{subject: "A password was set for your Alternera login"} = mail}
    assert mail.text_body =~ "If this was not you"
    assert login_of(ctx).sign_in_with == :password
    assert hd(login_of(ctx).events)["what"] == "chose a password instead of a link"
    refute GuestLogins.link_allowed?(reload(user))
  end

  test "passwords that differ are refused and nothing changes", ctx do
    {user, conn, token} = guest!(ctx, %{"sign_in_with" => "link"})
    {:ok, view, _html} = live(conn, "/guest/sign-in")
    view |> form("#guest-way-pick", %{"way" => "password"}) |> render_change()

    view
    |> form("#guest-use-password", %{
      "password" => %{"password" => @password, "password_confirmation" => "something-else"}
    })
    |> render_submit()

    assert has_element?(view, "#guest-sign-in-error", "8 characters")
    assert alive?(token)
    assert is_nil(reload(user).hashed_password)
    assert login_of(ctx).sign_in_with == :link
  end

  test "a password guest goes to a link: the password stops working", ctx do
    params = %{
      "sign_in_with" => "password",
      "password" => @password,
      "password_confirmation" => @password
    }

    {user, conn, token} = guest!(ctx, params)
    assert signs_in?(user, @password)

    {:ok, view, _html} = live(conn, "/guest/sign-in")
    assert has_element?(view, "#guest-change-password")
    view |> form("#guest-way-pick", %{"way" => "link"}) |> render_change()

    assert {:error, {:redirect, %{to: "/sign-in"}}} =
             view |> element("#guest-use-link-submit") |> render_click()

    refute alive?(token)
    refute signs_in?(user, @password)
    assert_receive {:email, %{subject: "You now sign in to Alternera with a link"}}
    assert is_nil(reload(user).hashed_password)
    assert login_of(ctx).sign_in_with == :link
    assert GuestLogins.link_allowed?(reload(user))
  end

  test "a password guest changes it with the current one", ctx do
    params = %{
      "sign_in_with" => "password",
      "password" => @password,
      "password_confirmation" => @password
    }

    {user, conn, token} = guest!(ctx, params)
    {:ok, view, _html} = live(conn, "/guest/sign-in")

    view
    |> form("#guest-change-password", %{
      "password" => %{
        "current_password" => "not-the-password",
        "password" => "a-new-password-2",
        "password_confirmation" => "a-new-password-2"
      }
    })
    |> render_submit()

    assert has_element?(view, "#guest-sign-in-error", "current password is wrong")
    assert alive?(token)

    assert {:error, {:redirect, %{to: "/sign-in"}}} =
             view
             |> form("#guest-change-password", %{
               "password" => %{
                 "current_password" => @password,
                 "password" => "a-new-password-2",
                 "password_confirmation" => "a-new-password-2"
               }
             })
             |> render_submit()

    refute alive?(token)
    assert_receive {:email, %{subject: "Your Alternera password was changed"}}
    assert signs_in?(user, "a-new-password-2")
    refute signs_in?(user, @password)
    assert hd(login_of(ctx).events)["what"] == "changed their password"
  end

  test "a guest with a password cannot set a new one without the current one", ctx do
    params = %{
      "sign_in_with" => "password",
      "password" => @password,
      "password_confirmation" => @password
    }

    {user, conn, token} = guest!(ctx, params)
    {:ok, view, _html} = live(conn, "/guest/sign-in")
    refute has_element?(view, "#guest-use-password")

    # Pushed by hand, past the page, the event is still refused.
    render_hook(view, "use_password", %{
      "password" => %{"password" => "taken-over-1", "password_confirmation" => "taken-over-1"}
    })

    assert has_element?(view, "#guest-sign-in-error", "change it with the current one")
    assert alive?(token)
    assert signs_in?(user, @password)
    refute signs_in?(user, "taken-over-1")
    refute_received {:email, _}
  end

  test "sign out everywhere ends this session and is recorded", ctx do
    {_user, conn, token} = guest!(ctx, %{"sign_in_with" => "link"})
    {:ok, view, _html} = live(conn, "/guest/sign-in")

    assert {:error, {:redirect, %{to: "/sign-in"}}} =
             view |> element("#guest-sign-out-everywhere") |> render_click()

    refute alive?(token)
    assert hd(login_of(ctx).events)["what"] == "signed out everywhere themselves"
  end

  test "the last sign-in and the one before come from the login" do
    at = fn days -> DateTime.add(DateTime.utc_now(), -days * 86_400) end

    login = %Alternera.Accounts.GuestLogin{
      last_seen_at: at.(0),
      events: [
        %{
          "at" => DateTime.to_iso8601(DateTime.add(at.(0), 1)),
          "what" => "signed in with a link"
        },
        %{"at" => DateTime.to_iso8601(at.(5)), "what" => "signed in with a link"},
        %{"at" => DateTime.to_iso8601(at.(6)), "what" => "signed out everywhere by Tom"}
      ]
    }

    {last, before} = GuestLogins.sign_ins(login)
    assert last == login.last_seen_at
    assert DateTime.to_date(before) == DateTime.to_date(at.(5))
  end

  describe "without mail" do
    setup do
      SystemSettings.put_test_override(:email, %{enabled: false})
      on_exit(fn -> SystemSettings.delete_test_override(:email) end)
    end

    test "a password guest is not offered a link", ctx do
      params = %{
        "sign_in_with" => "password",
        "password" => @password,
        "password_confirmation" => @password
      }

      {user, conn, _token} = guest!(ctx, params)
      {:ok, view, _html} = live(conn, "/guest/sign-in")

      assert has_element?(view, "#guest-way-link[disabled]")
      assert has_element?(view, "#guest-way", "a password is the only way in")
      assert {:error, _message} = GuestLogins.use_link(user)
      assert signs_in?(user, @password)
    end
  end

  test "someone who had a login before keeps it", ctx do
    other = create_tenant(%{name: "Northwind"})
    member = create_user(%{current_tenant_id: other.id})
    {:ok, sam} = People.update(ctx.sam, ctx.admin, %{email: to_string(member.email)})
    {:ok, _login} = Guests.invite(sam, ctx.admin, %{"email" => to_string(member.email)})
    drain()
    :ok = GuestLogins.accept_signed_in(login_of(ctx), member)

    refute GuestLogins.own_way?(member)
    assert {:error, _message} = GuestLogins.use_password(member, %{})

    {:ok, view, _html} = live(log_in_user(ctx.conn, member), "/guest/sign-in")
    assert has_element?(view, "#guest-way-own")
    refute has_element?(view, "#guest-way-pick")
  end
end
