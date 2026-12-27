defmodule AlterneraWeb.SimulationRunLive.LiveRunTest do
  @moduledoc """
  The page of a run that goes: a real, short run through the forward proxy.

  async: false: starts the forward listener, whose port is global, and the
  run, the proxy and the recorder are processes of the application, which
  reach the test's data in shared sandbox mode only.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers, only: [log_in_user: 2]
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.SimulatorFixtures
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.TrafficRepo
  alias Ecto.Adapters.SQL.Sandbox

  @moduletag timeout: 60_000

  setup %{conn: conn} do
    # `ConnCase` shares the main database only; exchanges are in the other.
    owner = Sandbox.start_owner!(TrafficRepo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    start_forward_proxy!()
    ctx = simulating()
    kim = MaskingFixtures.member(ctx.tenant, "developer", %{name: "Kim"})
    Map.merge(%{ctx | developer: kim}, %{conn: log_in_user(conn, kim)})
  end

  test "is followed, stopped by name and run again", ctx do
    saved = saved_request(ctx, "http://orders.example.com/list", %{name: "List orders"})

    mock =
      rule("mock", "mock", %{"host_pattern" => "orders.example.com", "mock_ids" => [mock(ctx).id]})

    run =
      start_run!(ctx, %{duration_seconds: 30, send_rows: [send_row(saved)], answer_rules: [mock]})

    :ok = Simulator.subscribe(run.id)
    {:ok, view, _html} = live(ctx.conn, "/tests/simulations/#{run.simulation_id}/runs/#{run.id}")
    assert has_element?(view, "#run-status", "Running")

    assert_receive {:simulation_run, _id, %{totals: %{"sent" => sent}}} when sent > 0, 10_000
    assert_receive {:simulation_run, _id, %{status: :running}}, 10_000
    assert has_element?(view, "#sent-0", "GET orders.example.com")
    assert has_element?(view, "#answer-0", "orders.example.com")
    assert has_element?(view, "#run-chart g[data-bar]")

    view |> element("#run-stop") |> render_click()
    assert %{status: :stopped} = await_end(run)
    assert has_element?(view, "#run-status", "Stopped by Kim")

    # What the row's link asks the monitor for is what was recorded.
    run_id = run.id

    assert [%{method: "GET", url: url, simulation_run_id: ^run_id} | _] = exchanges(ctx, 1)
    assert url =~ "orders.example.com"
    assert has_element?(view, ~s(#sent-0-requests[href*="url=orders.example.com"]))

    view |> element("#run-again") |> render_click()
    {to, _flash} = assert_redirect(view)
    assert [_, new_id] = Regex.run(~r"/tests/simulations/#{run.simulation_id}/runs/(.+)$", to)
    assert new_id != run.id

    {:ok, new} = Ash.get(SimulationRun, new_id, actor: ctx.developer, tenant: ctx.tenant.id)
    :ok = Simulator.subscribe(new.id)
    on_exit(fn -> Simulator.stop(new, "the test") end)
    :ok = Simulator.stop(new, "the test")
    await_end(new)
  end
end
