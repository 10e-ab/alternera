defmodule AlterneraWeb.SimulationLive.StartTest do
  @moduledoc """
  Start on a simulation's page: a real, short run through the forward proxy.

  async: false: starts the forward listener, whose port is global, and the
  run, the proxy and the recorder are processes of the application, which
  reach the test's data in shared sandbox mode only.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [log_in_user: 2]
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

  test "opens the run's page, and a second waits for the first", ctx do
    saved = saved_request(ctx, "http://orders.example.com/list", %{name: "List orders"})

    mock =
      rule("mock", "mock", %{"host_pattern" => "orders.example.com", "mock_ids" => [mock(ctx).id]})

    simulation =
      simulation(ctx, %{
        duration_seconds: 30,
        send_rows: [send_row(saved)],
        answer_rules: [mock]
      })

    path = "/tests/simulations/#{simulation.id}"
    {:ok, view, _html} = live(ctx.conn, path)
    {:ok, second, _html} = live(ctx.conn, path)

    view |> element("#simulation-start") |> render_click()
    {to, _flash} = assert_redirect(view)
    assert ["", run_id] = String.split(to, path <> "/runs/")

    {:ok, run} = Ash.get(SimulationRun, run_id, actor: ctx.developer, tenant: ctx.tenant.id)
    on_exit(fn -> Simulator.stop(run, "the test") end)
    assert run.started_by_id == ctx.developer.id

    second |> element("#simulation-start") |> render_click()
    assert has_element?(second, "#simulation-problems", "Not started")

    :ok = Simulator.subscribe(run.id)
    :ok = Simulator.stop(run, "the test")
    assert %{status: :stopped} = await_end(run)
  end
end
