defmodule AlterneraProxyWeb.ObservatoryRunControlTest do
  @moduledoc """
  Who may start and abort runs from the Observatory run list.

  A run is installation-wide work, so the Run and Abort events take the role
  the MCP run tools ask for: a super admin, or a tenant admin or test admin of
  the tenant the tab works in. The page itself opens for any signed-in user,
  so the events are pushed by hand here, as a hand-crafted LiveView message
  would be: hiding the buttons is not the gate.
  """
  # async, grouped: see `AlterneraProxyWeb.ObservatoryAbortTest`. The runs sit
  # in this test's private sandbox; the `:observatory` group keeps the modules
  # that share the global `observatory:runs` topic from running together.
  use AlterneraProxyWeb.ConnCase, async: true, group: :observatory

  # An allowed abort ends in `RunAbort`, which cancels the run's Oban jobs
  # through the Oban repo, sandboxed only under this tag.
  @moduletag :use_oban_repo

  import Ecto.Query
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.TestRun

  @actor AlterneraProxy.SystemActor.new()
  @refusal %{type: "error", message: "Test admin access required"}

  setup do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    {:ok, tenant: create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})}
  end

  defp member(conn, tenant, role) do
    user =
      create_user(%{
        email: "obs_#{role}_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!"
      })

    # `create_user/1` with a `current_tenant_id` makes a tenant admin, so the
    # membership and the default tenant are set here instead.
    create_membership(user, tenant, role)

    user =
      Ash.update!(user, %{current_tenant_id: tenant.id},
        action: :set_current_tenant,
        authorize?: false
      )

    log_in_user(conn, user)
  end

  defp running_run do
    run =
      TestRun.create!(
        %{
          type: :download,
          protocol: "http1",
          trigger: :manual,
          git_sha: "abc",
          git_branch: "main"
        },
        actor: @actor
      )

    TestRun.start!(run.id, %{}, actor: @actor)
  end

  defp pull_jobs do
    AlterneraProxy.Repo.aggregate(
      from(j in Oban.Job, where: j.worker == "AlterneraProxy.Observatory.PullWorker"),
      :count
    )
  end

  describe "a log viewer" do
    test "is refused trigger_system pushed by hand, and nothing is enqueued", %{
      conn: conn,
      tenant: tenant
    } do
      {:ok, view, _} = live(member(conn, tenant, "log_viewer"), "/observatory?tab=system")

      render_hook(view, "trigger_system", %{})

      assert_push_event(view, "notification", @refusal)
      assert pull_jobs() == 0
      assert Ash.read!(TestRun, actor: @actor) == []
    end

    test "is refused every other run-control event", %{conn: conn, tenant: tenant} do
      {:ok, view, _} = live(member(conn, tenant, "log_viewer"), "/observatory?tab=load")

      for event <- ~w(trigger_load trigger_conformance trigger_download abort_queued) do
        render_hook(view, event, %{})
        assert_push_event(view, "notification", @refusal)
      end

      assert pull_jobs() == 0
    end

    test "is refused abort_current pushed by hand, and the run keeps running", %{
      conn: conn,
      tenant: tenant
    } do
      run = running_run()
      {:ok, view, _} = live(member(conn, tenant, "log_viewer"), "/observatory?tab=download")

      render_hook(view, "abort_current", %{})

      assert_push_event(view, "notification", @refusal)
      assert Ash.get!(TestRun, run.id, actor: @actor).status == :running
    end

    test "is shown neither the Run nor the Abort controls", %{conn: conn, tenant: tenant} do
      running_run()
      {:ok, view, _} = live(member(conn, tenant, "log_viewer"), "/observatory?tab=download")

      refute has_element?(view, "#run-download-button")
      refute has_element?(view, "button[phx-click=abort_current]")
    end
  end

  describe "a test admin" do
    # An abort event stands in for the trigger events here: Oban runs inline
    # in tests, so an allowed `trigger_system` would start the real suite.
    test "is not refused abort_queued pushed by hand", %{conn: conn, tenant: tenant} do
      {:ok, view, _} = live(member(conn, tenant, "test_admin"), "/observatory?tab=system")

      render_hook(view, "abort_queued", %{})

      refute_push_event(view, "notification", @refusal)
    end

    # The allowed path of a trigger event, without a run: the page is told
    # its runner is missing before the event, so the handler's own first
    # check answers and nothing can be enqueued (Oban is inline in tests, and
    # an enqueued run is a real one).
    test "passes the gate on trigger_system and reaches the handler's own checks",
         %{conn: conn, tenant: tenant} do
      {:ok, view, _} = live(member(conn, tenant, "test_admin"), "/observatory?tab=system")

      :sys.replace_state(view.pid, fn state ->
        put_in(state.socket.assigns.runner_available?, false)
      end)

      render_hook(view, "trigger_system", %{})

      refute_push_event(view, "notification", @refusal)
      assert Process.alive?(view.pid)
      assert pull_jobs() == 0
    end

    test "aborts the running run with the button", %{conn: conn, tenant: tenant} do
      run = running_run()
      {:ok, view, _} = live(member(conn, tenant, "test_admin"), "/observatory?tab=download")

      assert has_element?(view, "#run-download-button")
      view |> element("button[phx-click=abort_current]") |> render_click()

      assert Ash.get!(TestRun, run.id, actor: @actor).status == :cancelled
    end

    test "is refused once the membership is demoted while the page is open", %{
      conn: conn,
      tenant: tenant
    } do
      run = running_run()
      {:ok, view, _} = live(member(conn, tenant, "test_admin"), "/observatory?tab=download")

      # Straight in the table: the role is what the event reads back, and a
      # membership write would also reload the page (`:access_changed`).
      AlterneraProxy.Repo.update_all(
        from(m in "user_tenant_memberships", where: m.tenant_id == type(^tenant.id, Ecto.UUID)),
        set: [role: "log_viewer"]
      )

      render_hook(view, "abort_current", %{})

      assert_push_event(view, "notification", @refusal)
      assert Ash.get!(TestRun, run.id, actor: @actor).status == :running
      refute has_element?(view, "button[phx-click=abort_current]")
    end
  end

  describe "the run detail page" do
    test "a log viewer is refused abort_run pushed by hand, and the run keeps running", ctx do
      run = running_run()
      conn = member(ctx.conn, ctx.tenant, "log_viewer")

      {:ok, view, _html} = live(conn, "/observatory/runs/#{run.id}")
      render_hook(view, "abort_run", %{})

      assert Ash.get!(TestRun, run.id, actor: @actor).status == :running
    end

    test "a test admin aborts the run", ctx do
      run = running_run()
      conn = member(ctx.conn, ctx.tenant, "test_admin")

      {:ok, view, _html} = live(conn, "/observatory/runs/#{run.id}")
      render_hook(view, "abort_run", %{})

      assert Ash.get!(TestRun, run.id, actor: @actor).status == :cancelled
    end
  end
end
