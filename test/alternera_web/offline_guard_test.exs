defmodule AlterneraWeb.OfflineGuardTest do
  @moduledoc """
  A page while the database is away: one that is opened shows the notice and
  opens when it is back, and one that is open neither crashes nor loses what
  was typed in it.
  """
  # async: false — the offline mode's snapshot, the health check and the copy
  # are global (`Alternera.OutageHelpers`).
  use AlterneraWeb.ConnCase, async: false

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.OutageHelpers
  import Alternera.TestHelpers
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.OfflineGuardPage
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.SignInCopy.Loader
  alias AlterneraWeb.OfflineGuard
  alias AlterneraWeb.OfflineSignIn

  @gone %DBConnection.ConnectionError{message: "connection refused"}

  setup %{conn: conn} do
    raise_module_level(OfflineGuard, :error)
    answers = start_health_check()
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, name: "Anna"})
    %{answers: answers, tenant: tenant, user: user, conn: log_in_user(conn, user)}
  end

  defp open(conn, session \\ %{}) do
    live_isolated(conn, OfflineGuardPage, session: Map.put(session, "test", self()))
  end

  # The test's own connection would answer.
  defp raise_as_a_query do
    Alternera.Repo.note_failure([], %{}, %{result: {:error, @gone}}, nil)
    raise @gone
  end

  # What a message that waits five seconds does when they have passed.
  defp pass_the_wait(view, message), do: send(view.pid, message)

  describe "a page that is opened" do
    test "shows the notice in its frame, and is loaded again when the database is back", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, html} = live(ctx.conn, "/systems?tenant_id=#{ctx.tenant.id}")

      assert html =~ "The database is offline. No data could be read."
      assert has_element?(view, "#page-title", "Systems")
      assert has_element?(view, "#database-banner", "The database is offline since")
      assert has_element?(view, "#tenant-switcher-button", ctx.tenant.name)
      refute has_element?(view, "#header-assistant-toggle")

      come_back(ctx)
      assert_redirect(view, "/systems?tenant_id=#{ctx.tenant.id}")
    end

    test "is not mounted", ctx do
      turn_on()
      go_offline(ctx)
      {:ok, view, html} = open(ctx.conn)
      assert html =~ "data-offline-part"
      refute_received {:mounted, _pid}

      # Nothing it is sent reaches it.
      send(view.pid, {:do, fn -> raise "reached" end})
      assert render(view) =~ "data-offline-part"
    end

    test "has the notice when its mount fails as the database goes", ctx do
      turn_on()

      log =
        capture_log(fn ->
          {:ok, _view, html} = open(ctx.conn, %{"mount" => "gone"})
          assert html =~ "data-offline-part"
        end)

      assert log =~ "The page could not be opened"
      assert_raise RuntimeError, fn -> open(ctx.conn, %{"mount" => "bug"}) end
    end

    test "raises as ever with the mode off", ctx do
      assert_raise Ash.Error.Unknown.UnknownError, fn -> open(ctx.conn, %{"mount" => "gone"}) end
    end

    test "by one who has to change the password does not go in circles", ctx do
      turn_on()
      conn = log_in_user(build_conn(), ctx.user)
      Ash.Seed.update!(ctx.user, %{must_change_password: true})
      SignInCopy.changed({:user, ctx.user.id})
      go_offline(ctx)

      assert {:error, {:redirect, %{to: "/change-password"}}} = live(conn, "/systems")
      {:ok, _view, html} = live(conn, "/change-password")
      assert html =~ "No data could be read"
    end
  end

  describe "a database that is read-only" do
    test "opens every page, also for one who signed in since", ctx do
      turn_on()
      make_read_only(ctx)
      password = "correct horse battery 1"
      hash = Bcrypt.hash_pwd_salt(password)
      Ash.Seed.update!(ctx.user, %{hashed_password: hash})
      SignInCopy.changed({:user, ctx.user.id})
      Loader.settle()

      {:ok, code} = OfflineSignIn.sign_in(to_string(ctx.user.email), password, nil)
      {:ok, _user, token} = OfflineSignIn.exchange(code)
      assert SignInCopy.answers?()
      conn = init_test_session(build_conn(), %{"user_token" => token})

      {:ok, view, html} = live(conn, "/systems?tenant_id=#{ctx.tenant.id}")
      refute html =~ "No data could be read"
      assert has_element?(view, "#database-banner", "The database is read-only since")
    end

    test "says so when an event cannot save, and keeps the page", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      make_read_only(ctx)
      set_part(view, fn -> raise "cannot execute UPDATE in a read-only transaction" end)
      capture_log(fn -> view |> element("#run") |> render_click() end)

      assert_push_event(view, "notification", %{
        message: "The database is read-only. Nothing was changed."
      })
    end
  end

  describe "a page that is open" do
    test "gets the banner and loses it, and keeps what is typed", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.conn, "/docs")
      refute has_element?(view, "#database-banner")

      :ok = Declaration.declare("Johan")

      assert_eventually(fn ->
        assert has_element?(view, "#database-banner", "Johan declared the database offline at")
      end)

      assert has_element?(view, ~s(#database-banner[role="status"] a), "See what works")
      Declaration.withdraw("Johan")
      assert_eventually(fn -> refute has_element?(view, "#database-banner") end)
    end

    test "says that nothing was changed when an event fails, and goes on", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      view |> element("#typed") |> render_change(%{text: "half a sentence"})
      go_away(ctx)

      for run <- [fn -> raise @gone end, fn -> exit(:timeout) end] do
        set_part(view, run)

        assert capture_log(fn -> view |> element("#run") |> render_click() end) =~
                 "Nothing was changed"

        assert_push_event(view, "notification", %{
          type: "error",
          message: "The database is offline. Nothing was changed."
        })
      end

      assert has_element?(view, ~s(#typed input[value="half a sentence"]))
    end

    test "handles a result that fails like an event", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      go_away(ctx)

      capture_log(fn ->
        send(view.pid, {:await, fn -> fn -> raise @gone end end})
        render_async(view)
      end)

      assert_push_event(view, "notification", %{type: "error"})
      assert render(view) =~ "guarded"
    end

    test "tries a message again once the database answers", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      go_away(ctx)
      tries = :counters.new(1, [])

      message =
        {:do,
         fn ->
           :counters.add(tries, 1, 1)
           if :counters.get(tries, 1) == 1, do: raise(@gone)
         end}

      assert capture_log(fn ->
               send(view.pid, message)
               render(view)
             end) =~ "tried again later"

      # Still away: it waits again without being tried.
      pass_the_wait(view, message)
      render(view)
      assert :counters.get(tries, 1) == 1

      come_back(ctx)
      # The timer's own, not one this test sends.
      assert_receive :done, 6_000
      assert has_element?(view, "#done", "1")
    end

    test "draws a component again that could not be updated", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      go_away(ctx)
      away? = :atomics.new(1, [])

      given = fn -> if :atomics.get(away?, 1) == 0, do: raise(@gone), else: :again end

      assert capture_log(fn ->
               send(view.pid, {:give, given})
               render(view)
             end) =~ "drawn again later"

      assert has_element?(view, "#run", ":given")
      :atomics.put(away?, 1, 1)
      come_back(ctx)
      assert_eventually(fn -> assert has_element?(view, "#run", ":again") end, timeout: 7_000)
    end

    test "takes one that logs its error and goes on with nothing for failed", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      go_offline(ctx)

      swallow = fn ->
        try do
          raise_as_a_query()
        rescue
          DBConnection.ConnectionError -> []
        end
      end

      # The page: what it had stays.
      log =
        capture_log(fn ->
          send(view.pid, {:do, swallow})
          render(view)
        end)

      assert log =~ "tried again later"
      assert has_element?(view, "#done", "0")

      # Its component too, until the database is back.
      away? = :atomics.new(1, [])

      given = fn ->
        if :atomics.get(away?, 1) == 0, do: swallow.()
        if :atomics.get(away?, 1) == 0, do: :nothing, else: :read
      end

      capture_log(fn ->
        send(view.pid, {:give, given})
        render(view)
      end)

      assert has_element?(view, "#run", ":given")
      :atomics.put(away?, 1, 1)
      come_back(ctx)
      assert_eventually(fn -> assert has_element?(view, "#run", ":read") end, timeout: 7_000)
      assert_eventually(fn -> assert has_element?(view, "#done", "1") end, timeout: 7_000)
    end

    test "goes to the address it could not read when the database is back", ctx do
      turn_on()
      {:ok, view, _html} = live(ctx.conn, "/search")
      :ok = Declaration.declare("the test")
      on_exit(fn -> Declaration.withdraw("the test") end)
      assert_eventually(fn -> refute DatabaseHealth.readable?() end, timeout: 3_000)

      capture_log(fn -> render_patch(view, "/search?url=orders") end)

      assert_push_event(view, "notification", %{
        message: "The database is offline. No data could be read."
      })

      assert Process.alive?(view.pid)
      :ok = Declaration.withdraw("the test")
      assert_patch(view, "/search?url=orders", 3_000)
    end

    test "stays when the database is gone before anybody has noticed", ctx do
      turn_on()
      {:ok, view, _html} = open(ctx.conn)
      assert DatabaseHealth.readable?()

      log =
        capture_log(fn ->
          send(view.pid, {:do, fn -> raise @gone end})
          render(view)
        end)

      assert log =~ "A message is tried again later"
      assert Process.alive?(view.pid)
    end

    test "raises as ever while the database answers, and with the mode off", ctx do
      Process.flag(:trap_exit, true)

      # With the mode on a lost connection is an outage nobody has noticed yet.
      for {turn, error} <- [{fn -> :ok end, @gone}, {&turn_on/0, %ArgumentError{}}] do
        turn.()
        {:ok, view, _html} = open(ctx.conn)
        ref = Process.monitor(view.pid)

        capture_log(fn ->
          send(view.pid, {:do, fn -> raise error end})
          assert_receive {:DOWN, ^ref, _, _, {^error, _stack}}
        end)
      end
    end
  end

  # The component runs what it was last given, which must not fail as it is given.
  defp set_part(view, run) do
    given = :atomics.new(1, [])

    send(
      view.pid,
      {:give,
       fn ->
         if :atomics.add_get(given, 1, 1) == 1, do: :given, else: run.()
       end}
    )

    render(view)
  end

  test "an event of the command palette reaches a page that is guarded", ctx do
    {:ok, view, _html} = open(ctx.conn)

    render_hook(view, "palette_action", %{
      "event" => "typed",
      "params" => Jason.encode!(%{text: "from the palette"})
    })

    assert has_element?(view, ~s(#typed input[value="from the palette"]))
  end

  test "keeps the page when one of its hooks fails, and raises with the database there", ctx do
    turn_on()
    socket = %Phoenix.LiveView.Socket{view: OfflineGuardPage}
    fail = fn -> raise "connection refused" end
    assert_raise RuntimeError, fn -> OfflineGuard.keep(socket, fail) end

    go_offline(ctx)
    log = capture_log(fn -> assert OfflineGuard.keep(socket, fail) == socket end)
    assert log =~ "connection refused"
  end
end
