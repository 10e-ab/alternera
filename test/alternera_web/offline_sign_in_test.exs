defmodule AlterneraWeb.OfflineSignInTest do
  @moduledoc """
  Signing in to Alternera itself, and staying signed in, while the database is
  away and as it comes back.
  """
  # async: false — the offline mode's snapshot, the health check and the copy
  # are global (`Alternera.OutageHelpers`).
  use AlterneraWeb.ConnCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.OutageHelpers
  import Alternera.TestHelpers
  import Ecto.Query, only: [where: 2]
  import Phoenix.LiveViewTest

  alias Alternera.Accounts.Token
  alias Alternera.Accounts.User
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias Alternera.Proxy.SignInCopy.Pending
  alias Alternera.Proxy.SignInCopy.Rows
  alias Alternera.Repo
  alias AlterneraWeb.OfflineSignIn
  alias AshAuthentication.Jwt
  alias AshAuthentication.TokenResource

  @password "password123"
  @topic "proxy:sign_in_pending"

  setup do
    for module <- [SignInCopy, Loader, Pending, OfflineSignIn, AlterneraWeb.SignInLive],
        do: raise_module_level(module, :error)

    answers = start_health_check()
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id})
    %{answers: answers, tenant: tenant, user: user, email: to_string(user.email)}
  end

  defp token_of(user) do
    {:ok, token, _claims} = Jwt.token_for_user(user)
    token
  end

  defp jti(token) do
    {:ok, %{"jti" => jti}} = Jwt.peek(token)
    jti
  end

  defp purpose(token), do: Repo.get(Token, jti(token)) |> then(&(&1 && &1.purpose))

  defp offline_session(email) do
    {:ok, code} = OfflineSignIn.sign_in(email, @password, nil)
    {:ok, user, token} = OfflineSignIn.exchange(code)
    {user, token}
  end

  defp loaded(token) do
    build_conn()
    |> Phoenix.ConnTest.init_test_session(%{"user_token" => token})
    |> AlterneraWeb.SessionUser.load()
  end

  describe "a session from before the outage" do
    test "goes on, and one that was ended does not", ctx do
      turn_on()
      good = token_of(ctx.user)
      ended = token_of(ctx.user)
      :ok = TokenResource.Actions.revoke(Token, ended)
      go_away(ctx)

      assert loaded(good).assigns.current_user.id == ctx.user.id
      assert OfflineSignIn.user(good).email == ctx.user.email

      conn = loaded(ended)
      assert conn.assigns.current_user == nil
      # The database has the last word.
      assert Plug.Conn.get_session(conn, "user_token") == ended
    end

    test "ends with every other one when the password is changed", ctx do
      turn_on()
      token = token_of(ctx.user)
      Loader.settle()
      assert SignInCopy.session?(jti(token), ctx.user.id)

      ctx.user
      |> Ash.Changeset.for_update(
        :change_password,
        %{
          current_password: @password,
          password: "another-password",
          password_confirmation: "another-password"
        },
        actor: ctx.user
      )
      |> Ash.update!()

      go_away(ctx)
      refute SignInCopy.session?(jti(token), ctx.user.id)
      assert {:error, :refused} = OfflineSignIn.sign_in(ctx.email, @password, nil)
      assert {:ok, _code} = OfflineSignIn.sign_in(ctx.email, "another-password", nil)
    end

    test "is not one of somebody else, nor a token for something else", ctx do
      turn_on()
      other = create_user()
      token = token_of(ctx.user)
      {:ok, reset, _} = Jwt.token_for_user(ctx.user, %{"act" => "reset_password_with_token"})
      {:ok, short, _} = Jwt.token_for_user(ctx.user, %{}, purpose: :sign_in)
      go_away(ctx)

      refute SignInCopy.session?(jti(token), other.id)
      assert OfflineSignIn.user(reset) == nil
      assert OfflineSignIn.user(short) == nil
      assert OfflineSignIn.user(token <> "x") == nil
      assert OfflineSignIn.user(nil) == nil
    end
  end

  describe "signing in" do
    test "on the page, and the session is as good when the database is back", ctx do
      turn_on()
      go_away(ctx)
      {:ok, view, _html} = live(ctx.conn, "/sign-in")

      view
      |> element("#sign-in-form")
      |> render_submit(%{user: %{email: String.upcase(ctx.email), password: @password}})

      conn = view |> form("form[action='/sign-in/offline']") |> follow_trigger_action(ctx.conn)
      assert redirected_to(conn) == "/monitor"
      token = Plug.Conn.get_session(conn, "user_token")
      assert Plug.Conn.get_session(conn, :live_socket_id) =~ "users_sessions:"
      assert OfflineSignIn.user(token).id == ctx.user.id
      assert purpose(token) == nil

      come_back(ctx)
      # Not written yet: the copy goes on, or the database would refuse it.
      assert SignInCopy.answers?()
      assert loaded(token).assigns.current_user.id == ctx.user.id

      Pending.write_now()
      refute SignInCopy.answers?()
      assert purpose(token) == "user"
      assert loaded(token).assigns.current_user.id == ctx.user.id
      assert Ash.get!(User, ctx.user.id, authorize?: false).last_signed_in_at
    end

    test "is refused with a wrong password, for nobody, and for who is turned off", ctx do
      turn_on()
      off = create_user()
      Ash.update!(off, %{disabled: true}, action: :update_admin_status, authorize?: false)
      go_away(ctx)

      for {login, password} <- [
            {ctx.email, "wrong"},
            {"nobody@example.com", @password},
            {to_string(off.email), @password},
            {%{"x" => 1}, @password}
          ],
          do: assert({:error, :refused} = OfflineSignIn.sign_in(login, password, nil))
    end

    test "waits for the database when a password has to be chosen first", ctx do
      Repo.update_all(where(User, id: ^ctx.user.id), set: [must_change_password: true])
      turn_on()
      go_away(ctx)
      assert {:error, :refused} = OfflineSignIn.sign_in(ctx.email, "wrong", nil)
      assert {:error, :password_change} = OfflineSignIn.sign_in(ctx.email, @password, nil)
    end

    test "is held back after too many wrong passwords", ctx do
      turn_on()
      go_away(ctx)

      Alternera.ScopedEnv.put_test_override(:sign_in_throttle, enabled: true)

      results = for _ <- 1..30, do: OfflineSignIn.sign_in(ctx.email, "wrong", {203, 0, 113, 9})
      assert {:error, {:throttled, _ms}} = List.last(results)
    end

    test "goes this way too when the database answers and cannot save", ctx do
      turn_on()
      # A standby.
      Agent.update(ctx.answers, fn _ -> {:ok, %{rows: [[true]]}} end)

      assert_eventually(fn -> assert DatabaseHealth.status().state == :cannot_save end,
        timeout: 3_000
      )

      refute OfflineSignIn.active?()
      assert OfflineSignIn.signs_in?()
      {:ok, code} = OfflineSignIn.sign_in(ctx.email, @password, nil)
      {:ok, _user, token} = OfflineSignIn.exchange(code)
      # The database has not heard of the session.
      assert OfflineSignIn.active?()
      assert loaded(token).assigns.current_user.id == ctx.user.id
    end

    test "takes its code once", ctx do
      turn_on()
      go_away(ctx)
      {:ok, code} = OfflineSignIn.sign_in(ctx.email, @password, nil)
      assert {:ok, _user, _token} = OfflineSignIn.exchange(code)
      assert OfflineSignIn.exchange(code) == :error
      assert OfflineSignIn.exchange("made up") == :error
      assert OfflineSignIn.exchange(nil) == :error

      conn = post(ctx.conn, "/sign-in/offline", %{"token" => code})
      assert redirected_to(conn) == "/sign-in"
      refute Plug.Conn.get_session(conn, "user_token")
    end

    test "as admin finds the super admin in the free edition, and nobody else", ctx do
      admin = create_user(%{is_super_admin: true})
      turn_on()
      go_away(ctx)
      Alternera.Licensing.put_test_override(:pro, false)
      expected = SignInCopy.super_admin()
      assert {:ok, %{id: id}} = Alternera.Admin.super_admin()
      assert expected.id == id
      assert {:error, :refused} = OfflineSignIn.sign_in(to_string(admin.email), @password, nil)
    end
  end

  describe "a session begun with a password that was changed meanwhile" do
    setup ctx do
      turn_on()
      go_away(ctx)
      {_user, token} = offline_session(ctx.email)
      # On a node that had the database, and that this one did not hear from.
      changed = [hashed_password: Bcrypt.hash_pwd_salt("another-password")]
      User |> where(id: ^ctx.user.id) |> Repo.update_all(set: changed)
      %{token: token}
    end

    test "is ended when it is written, with the pages it has open", ctx do
      Phoenix.PubSub.subscribe(Alternera.PubSub, "user_status:#{ctx.user.id}")
      assert OfflineSignIn.user(ctx.token)

      come_back(ctx)
      Pending.write_now()
      assert purpose(ctx.token) == "revocation"
      assert_receive :sessions_revoked
      assert loaded(ctx.token).assigns.current_user == nil
    end

    test "is no good once the copy has the new password", ctx do
      SignInCopy.put({:user, ctx.user.id}, Rows.read({:user, ctx.user.id}))
      assert OfflineSignIn.user(ctx.token) == nil
    end
  end

  describe "signing out" do
    test "counts at once, and in the database when it is back", ctx do
      turn_on()
      token = token_of(ctx.user)
      go_away(ctx)
      {_user, second} = offline_session(ctx.email)

      for signed_in <- [token, second] do
        conn =
          build_conn()
          |> Phoenix.ConnTest.init_test_session(%{"user_token" => signed_in})
          |> delete("/sign-out")

        assert conn.status == 302
        assert OfflineSignIn.user(signed_in) == nil
      end

      come_back(ctx)
      assert loaded(token).assigns.current_user == nil
      Pending.write_now()
      assert purpose(token) == "revocation"
      assert purpose(second) == "revocation"
      assert loaded(second).assigns.current_user == nil
    end
  end

  describe "what waits for the database" do
    test "is in a file that a restart reads, and is not readable in it", ctx do
      turn_on()
      go_away(ctx)
      {_user, token} = offline_session(ctx.email)
      path = :sys.get_state(Pending).path
      refute File.read!(path) =~ ctx.user.id

      :ets.delete_all_objects(:proxy_sign_in_pending)
      pid = Process.whereis(Pending)
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      assert_eventually(fn -> assert Pending.any?() end)
      assert OfflineSignIn.user(token).id == ctx.user.id

      come_back(ctx)
      Pending.write_now()
      refute File.exists?(path)
    end

    test "is taken from another node, and dropped when that node has written it", ctx do
      turn_on()
      go_away(ctx)
      {_user, token} = offline_session(ctx.email)
      [entry] = Pending.all()
      sealed = sealed(entry)
      Pending.forget_all()
      assert OfflineSignIn.user(token) == nil

      send_as_other({:entries, :other@host, sealed})
      assert OfflineSignIn.user(token).id == ctx.user.id

      send_as_other({:written, :other@host, [entry.id]})
      refute Pending.any?()
    end

    test "ends here when it was ended on another node", ctx do
      turn_on()
      go_away(ctx)
      {user, token} = offline_session(ctx.email)
      [begun] = Pending.all()

      :ok =
        Pending.add(:signed_out, %{
          jti: begun.jti,
          user_id: user.id,
          expires_at: begun.expires_at
        })

      ended = Enum.find(Pending.all(), &(&1.kind == :signed_out))
      Pending.forget_all()

      # This node knows the session, and then hears that it has ended.
      send_as_other({:entries, :other@host, sealed(begun)})
      assert OfflineSignIn.user(token).id == user.id
      send_as_other({:entries, :other@host, sealed(ended)})
      assert OfflineSignIn.user(token) == nil
    end

    test "does not begin with a code that was used on another node", ctx do
      turn_on()
      go_away(ctx)
      :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
      {:ok, code} = OfflineSignIn.sign_in(ctx.email, @password, nil)
      assert {:ok, _user, _token} = OfflineSignIn.exchange(code)
      assert_receive {:used, _node, id, until}

      # This node has not seen it, until the other tells.
      :ets.delete(:proxy_sign_in_used, id)
      send_as_other({:used, :other@host, id, until})
      assert OfflineSignIn.exchange(code) == :error
    end

    test "is written by itself once the database takes writes", ctx do
      turn_on()
      go_away(ctx)
      {_user, token} = offline_session(ctx.email)
      come_back(ctx)
      assert_eventually(fn -> refute Pending.any?() end, timeout: 5_000)
      assert purpose(token) == "user"
    end
  end

  defp sealed(entry), do: [entry] |> :erlang.term_to_binary() |> Alternera.Vault.encrypt!()

  defp send_as_other(message) do
    Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message)
    :sys.get_state(Pending)
  end
end
