defmodule AlterneraProxy.Proxy.PreemptiveDrainTest do
  @moduledoc """
  The preemptive drain lever and the `prep_stop/1` hook that makes a SIGTERM
  visible to a load balancer — round-one item 2 of the LB rollout in
  `docs/MULTI_INSTANCE_DEPLOYMENT_PLAN.md`.

  `async: false`: every assertion here flips a node-wide `:persistent_term`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Proxy.HttpProxyServer
  alias AlterneraProxy.Proxy.ProxyHelpers

  @draining_key {HttpProxyServer, :draining}
  @shutting_down_key {HttpProxyServer, :shutting_down}

  setup context do
    # The test env runs at `level: :none`, so nothing would reach capture_log.
    # Module-scoped so other files keep their own level, and only for the tests
    # tagged `:asserts_logs`: every test here flips the drain flag, and with the
    # level raised for all of them the transitions of the ones that assert
    # nothing about logs printed straight into the suite's output.
    if context[:asserts_logs] do
      Logger.put_module_level(ProxyHelpers, :info)
      Logger.put_module_level(AlterneraProxy.Application, :info)

      on_exit(fn ->
        Logger.delete_module_level(ProxyHelpers)
        Logger.delete_module_level(AlterneraProxy.Application)
      end)
    end

    draining = :persistent_term.get(@draining_key, false)
    shutting_down = :persistent_term.get(@shutting_down_key, false)
    hold = Application.get_env(:alternera_proxy, :proxy, [])

    on_exit(fn ->
      :persistent_term.put(@draining_key, draining)
      :persistent_term.put(@shutting_down_key, shutting_down)
      Application.put_env(:alternera_proxy, :proxy, hold)
    end)

    :ok
  end

  defp put_hold_seconds(seconds) do
    proxy = Application.get_env(:alternera_proxy, :proxy, [])

    Application.put_env(
      :alternera_proxy,
      :proxy,
      Keyword.put(proxy, :shutdown_drain_hold_seconds, seconds)
    )
  end

  describe "the drain flag" do
    test "starts clear, is set by start_draining/0 and cleared by stop_draining/0" do
      ProxyHelpers.stop_draining()
      refute ProxyHelpers.draining?()

      assert :ok = ProxyHelpers.start_draining()
      assert ProxyHelpers.draining?()

      assert :ok = ProxyHelpers.stop_draining()
      refute ProxyHelpers.draining?()
    end

    test "is exposed on HttpProxyServer, which is what an operator reaches for over RPC" do
      ProxyHelpers.stop_draining()

      assert :ok = HttpProxyServer.start_draining()
      assert HttpProxyServer.draining?()
      assert ProxyHelpers.draining?()

      assert :ok = HttpProxyServer.stop_draining()
      refute HttpProxyServer.draining?()
    end

    @tag :asserts_logs
    test "logs the transition once, not on every repeat" do
      ProxyHelpers.stop_draining()

      first = capture_log(fn -> ProxyHelpers.start_draining() end)
      assert first =~ "[proxy-drain]"
      assert first =~ "DRAINING"

      # An operator (or a retrying script) calling it twice should not produce
      # a second "the node just started draining" line.
      repeat = capture_log(fn -> ProxyHelpers.start_draining() end)
      refute repeat =~ "[proxy-drain]"

      assert ProxyHelpers.draining?()
    end
  end

  describe "separation from the shutdown flag" do
    test "draining does not make keep-alive loops bail" do
      # The distinction the whole feature rests on. `shutting_down?/0` is read
      # by the HTTP/1.1, HTTPS and CONNECT keep-alive loops to stop serving the
      # next request on a persistent connection. A preemptive drain must NOT
      # do that — the node keeps behaving normally so nothing in flight is
      # disturbed while the LB notices.
      :persistent_term.put(@shutting_down_key, false)
      ProxyHelpers.start_draining()

      refute ProxyHelpers.shutting_down?()
      assert ProxyHelpers.draining?()
    end

    test "reset_draining_on_boot/0 clears a flag left by a previous run in this VM" do
      # prep_stop/1 sets the flag on every stop and :persistent_term outlives
      # the application, so an in-VM restart would otherwise come back
      # permanently out of rotation — the same reason HttpProxyServer.init/1
      # resets :shutting_down.
      ProxyHelpers.start_draining()
      assert ProxyHelpers.draining?()

      assert :ok = ProxyHelpers.reset_draining_on_boot()
      refute ProxyHelpers.draining?()
    end

    test "stop_draining/0 does not touch the shutdown flag" do
      :persistent_term.put(@shutting_down_key, true)
      ProxyHelpers.stop_draining()

      assert ProxyHelpers.shutting_down?()
    end
  end

  describe "Application.prep_stop/1" do
    test "marks the node draining before the supervision tree comes down" do
      # Without this the 503 was unreachable on SIGTERM: OTP terminates
      # children in reverse and the Endpoint is listed after Proxy.Supervisor,
      # so `terminate/2` set :shutting_down only once Phoenix had already
      # stopped answering /up.
      ProxyHelpers.stop_draining()
      put_hold_seconds(0)

      assert :some_state = AlterneraProxy.Application.prep_stop(:some_state)
      assert ProxyHelpers.draining?()
    end

    test "does not hold when no hold is configured" do
      put_hold_seconds(0)

      {elapsed_us, _} = :timer.tc(fn -> AlterneraProxy.Application.prep_stop(:s) end)

      # The default has to stay free: it runs at the end of every test run and
      # on every local `mix phx.server` restart.
      assert elapsed_us < 200_000
    end

    @tag :asserts_logs
    test "holds for the configured window so the LB can poll" do
      put_hold_seconds(1)

      log =
        capture_log(fn ->
          {elapsed_us, state} = :timer.tc(fn -> AlterneraProxy.Application.prep_stop(:s) end)
          assert state == :s
          assert elapsed_us >= 1_000_000
        end)

      assert log =~ "pre-stop hold 1s"
      assert log =~ "pre-stop hold elapsed"
      assert ProxyHelpers.draining?()
    end

    @tag :asserts_logs
    test "logs and ignores a bad hold value rather than raising" do
      # A crash here aborts the orderly stop, which is much worse than a
      # missed drain window — but a misconfiguration must not be silent.
      put_hold_seconds("not-a-number")

      log =
        capture_log(fn ->
          {elapsed_us, state} = :timer.tc(fn -> AlterneraProxy.Application.prep_stop(:s) end)
          assert state == :s
          assert elapsed_us < 200_000
        end)

      assert log =~ "ignoring invalid shutdown_drain_hold_seconds"
      assert ProxyHelpers.draining?()

      put_hold_seconds(-5)
      assert capture_log(fn -> AlterneraProxy.Application.prep_stop(:s) end) =~ "ignoring invalid"
    end

    @tag :asserts_logs
    test "clamps an oversized hold so SIGKILL cannot land before the drain" do
      # The connection drain only runs once the tree starts coming down —
      # AFTER this hold. A hold past the orchestrator's grace period is
      # therefore SIGKILLed with no drain at all, worse than no hold.
      put_hold_seconds(600)

      # Use a hold of 0 in the actual sleep by intercepting: we cannot wait
      # 120s here, so assert the clamp through the log and the fact that the
      # function read the cap. The cap is asserted as a number to catch an
      # accidental change.
      log =
        capture_log(fn ->
          # Spawn so the (clamped, 120s) sleep does not block the test; we
          # only need the warning, which is emitted before the sleep.
          pid = spawn(fn -> AlterneraProxy.Application.prep_stop(:s) end)
          Process.sleep(100)
          Process.exit(pid, :kill)
        end)

      assert log =~ "shutdown_drain_hold_seconds=600 exceeds the 120s cap"
      assert log =~ "pre-stop hold 120s"
    end
  end
end
