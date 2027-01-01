defmodule AlterneraWeb.SessionUserTest do
  @moduledoc """
  A session that could not be read is not a session that ended: the user is
  refused with a 503 and keeps their token, where AshAuthentication's own
  answer signs them out.
  """

  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Repo
  alias AlterneraWeb.AccessUnreadableError
  alias AlterneraWeb.LiveSessionAuth
  alias AlterneraWeb.Plugs.ApiSessionAuth
  alias AlterneraWeb.Plugs.LoadSessionUser
  alias AlterneraWeb.SessionUser
  alias AshAuthentication.Jwt

  setup %{conn: conn} do
    user = create_user(%{current_tenant_id: create_tenant().id})
    token = conn |> log_in_user(user) |> get_session("user_token")
    {:ok, user: user, token: token}
  end

  defp session_conn(token), do: init_test_session(build_conn(), %{"user_token" => token})

  # As on a lost database: a bare process, which finds no sandbox connection,
  # so every read it makes fails.
  defp without_database(fun) do
    test = self()

    spawn(fn ->
      send(
        test,
        {:outcome,
         try do
           {:returned, fun.()}
         rescue
           error -> {:raised, error}
         end}
      )
    end)

    assert_receive {:outcome, outcome}, 10_000
    outcome
  end

  defp connected_mount(session) do
    socket = %Phoenix.LiveView.Socket{
      endpoint: AlterneraWeb.Endpoint,
      transport_pid: self(),
      assigns: %{__changed__: %{}, flash: %{}}
    }

    LiveSessionAuth.on_mount(:default, %{}, session, socket)
  end

  describe "a request" do
    test "finds the session's user", ctx do
      conn = ctx.token |> session_conn() |> LoadSessionUser.call([])
      assert conn.assigns.current_user.id == ctx.user.id
      assert get_session(conn, "user_token") == ctx.token
    end

    test "whose session cannot be read is a 503, not a sign-out", ctx do
      for plug <- [LoadSessionUser, ApiSessionAuth] do
        conn = session_conn(ctx.token)

        assert {:raised, %AccessUnreadableError{} = error} =
                 without_database(fn -> plug.call(conn, []) end)

        assert Plug.Exception.status(error) == 503
      end
    end

    test "whose later reads fail, after the token's row was read, is a 503 too", ctx do
      test = self()
      handler = {__MODULE__, test}

      # A pool whose server does not answer: nothing listens on port 1.
      unreachable =
        start_supervised!(
          {Repo,
           name: nil,
           hostname: "127.0.0.1",
           port: 1,
           pool: DBConnection.ConnectionPool,
           pool_size: 1,
           queue_target: 10,
           queue_interval: 10}
        )

      # From the token's row on, this process's reads fail.
      cut = fn _event, _measurements, %{source: source}, _config ->
        if self() == test and source == "tokens", do: Repo.put_dynamic_repo(unreachable)
      end

      :ok = :telemetry.attach(handler, [:alternera, :repo, :query], cut, nil)

      try do
        assert_raise AccessUnreadableError, fn -> SessionUser.refuse_unreadable!(ctx.token) end
        assert Repo.get_dynamic_repo() == unreachable
      after
        :telemetry.detach(handler)
        Repo.put_dynamic_repo(Repo)
      end
    end

    test "with a token of ours that is forged or expired drops it", ctx do
      [header, claims, _signature] = String.split(ctx.token, ".")
      forged = Enum.join([header, claims, Base.url_encode64("forged", padding: false)], ".")

      {:ok, decoded} = Jwt.peek(ctx.token)
      signer = Jwt.Config.token_signer(Alternera.Accounts.User)
      {:ok, expired} = Joken.Signer.sign(%{decoded | "exp" => 1}, signer)

      for token <- [forged, expired] do
        conn = token |> session_conn() |> LoadSessionUser.call([])
        assert conn.assigns.current_user == nil
        refute get_session(conn, "user_token")
      end
    end

    test "of a session that ended drops its token", ctx do
      :ok = AshAuthentication.TokenResource.revoke(Alternera.Accounts.Token, ctx.token)

      for token <- [ctx.token, "not-a-token"] do
        conn = token |> session_conn() |> LoadSessionUser.call([])
        assert conn.assigns.current_user == nil
        refute get_session(conn, "user_token")
      end
    end

    test "without a session asks nothing of the database" do
      conn = init_test_session(build_conn(), %{})

      assert {:returned, %{assigns: %{current_user: nil}}} =
               without_database(fn -> LoadSessionUser.call(conn, []) end)
    end
  end

  describe "a connected mount" do
    test "finds the session's user", ctx do
      assert {:cont, socket} = connected_mount(%{"user_token" => ctx.token})
      assert socket.assigns.current_user.id == ctx.user.id
    end

    test "whose session cannot be read fails, and is not sent to sign-in", ctx do
      assert {:raised, %AccessUnreadableError{}} =
               without_database(fn -> connected_mount(%{"user_token" => ctx.token}) end)
    end

    test "of a session that ended finds no user", ctx do
      :ok = AshAuthentication.TokenResource.revoke(Alternera.Accounts.Token, ctx.token)
      assert {:cont, socket} = connected_mount(%{"user_token" => ctx.token})
      assert socket.assigns.current_user == nil
    end
  end
end
