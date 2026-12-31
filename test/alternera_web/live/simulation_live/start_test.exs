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
  alias Alternera.Proxy.HttpExchange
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

  test "a mock made of a recorded answer answers its request, whatever test id it had", ctx do
    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "GET",
        url: "http://orders.example.com:8080/list?page=2",
        status_code: 200,
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/1.1",
        request_headers: %{"alternera-test-id" => "recorded"},
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "two orders",
        response_storage_type: :inline_text,
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    saved =
      saved_request(ctx, exchange.url, %{name: "List orders", source_exchange_id: exchange.id})

    simulation = simulation(ctx, %{send_rows: [send_row(saved)]})
    {:ok, view, _html} = live(ctx.conn, "/tests/simulations/#{simulation.id}")
    view |> element("#simulation-uncovered-0-answer") |> render_click()
    view |> form("#simulation-answer-form") |> render_submit()
    view |> form("#simulation-form") |> render_submit()
    view |> element("#simulation-start") |> render_click()
    {to, _flash} = assert_redirect(view)

    run =
      Ash.get!(SimulationRun, Path.basename(to), actor: ctx.developer, tenant: ctx.tenant.id)

    on_exit(fn -> Simulator.stop(run, "the test") end)
    :ok = Simulator.subscribe(run.id)
    assert %{totals: %{"sent" => sent, "failed" => 0}} = await_end(run)
    assert sent > 0
  end
end
