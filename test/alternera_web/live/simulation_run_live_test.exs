defmodule AlterneraWeb.SimulationRunLiveTest do
  @moduledoc """
  A run's page, drawn from stored runs: who may see it, what it shows, its
  filter and its links. A run that goes is `SimulationRunLive.LiveRunTest`'s,
  the words and sums `SimulationRunLive.ResultTest`'s.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [log_in_user: 2]
  import AlterneraWeb.ListHelpers, only: [visible_row_ids: 2]
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SystemActor
  alias Alternera.Testing.SimulationRun
  alias Alternera.Testing.Simulator
  alias Alternera.UUIDv7TestHelper

  setup %{conn: conn} do
    ctx = simulating()
    kim = MaskingFixtures.member(ctx.tenant, "developer", %{name: "Kim"})
    ctx = %{ctx | developer: kim}

    orders =
      saved_request(ctx, "http://shop.example.com/orders?token=not-to-be-shown", %{
        name: "Create order",
        method: "POST"
      })

    stock = saved_request(ctx, "http://shop.example.com/stock", %{name: "Check stock"})
    invoice = saved_request(ctx, "http://shop.example.com/invoices", %{name: "Create invoice"})
    mock = mock(ctx, %{name: "Payments"})

    simulation =
      simulation(ctx, %{
        name: "Black Friday orders",
        duration_seconds: 600,
        send_rows: [
          send_row(orders, %{"id" => "orders"}),
          send_row(stock, %{"id" => "stock"}),
          send_row(invoice, %{"id" => "invoice", "volume" => 0})
        ],
        answer_rules: [
          rule("pay", "mock", %{"host_pattern" => "pay.example.com", "mock_ids" => [mock.id]})
        ]
      })

    Map.merge(ctx, %{conn: log_in_user(conn, kim), simulation: simulation})
  end

  defp setup_of(simulation) do
    names = %{"orders" => "Create order", "stock" => "Check stock", "invoice" => "Create invoice"}

    %{
      "name" => simulation.name,
      "environment" => "Saved",
      "duration_seconds" => simulation.duration_seconds,
      "sent" =>
        for(
          row <- simulation.send_rows,
          do: Map.merge(row, %{"name" => names[row["id"]], "method" => "POST"})
        ),
      "answers" => simulation.answer_rules,
      "rest_mocks" => []
    }
  end

  defp totals do
    call = %{
      "method" => "POST",
      "host" => "shop.example.com",
      "calls" => 100,
      "answered_by" => "pipeline"
    }

    %{
      "elapsed_s" => 18,
      "planned" => 12_000,
      "sent" => 200,
      "failed" => 60,
      "not_sent" => 0,
      "rows" => [
        %{
          "id" => "stock",
          "planned" => 6000,
          "sent" => 100,
          "failed" => 0,
          "late_p95_ms" => 1.9,
          "sent_to" => [%{call | "method" => "GET"}],
          "led_to" => []
        },
        %{
          "id" => "orders",
          "planned" => 6000,
          "sent" => 100,
          "failed" => 60,
          "statuses" => %{"503" => 60, "200" => 40},
          "p50_ms" => 48.0,
          "p95_ms" => 1200.0,
          "late_p95_ms" => 1.9,
          "sent_to" => [call],
          "led_to" => [
            %{call | "host" => "pay.example.com", "calls" => 40, "answered_by" => "pay"}
          ]
        }
      ],
      "answers" => [
        %{"answered_by" => "pay", "calls" => 40},
        %{"answered_by" => "pipeline", "calls" => 200}
      ],
      "calls" => [],
      "held_hosts" => [],
      "held_by_recorder" => []
    }
  end

  @started ~U[2026-12-01 13:41:10.000000Z]

  defp stored_run(ctx, attrs \\ %{}, started_at \\ @started) do
    opts = [actor: SystemActor.new(), tenant: ctx.tenant.id]
    {setup, attrs} = Map.pop(attrs, :setup, setup_of(ctx.simulation))

    run =
      SimulationRun.create!(
        %{
          tenant_id: ctx.tenant.id,
          simulation_id: ctx.simulation.id,
          started_by_id: ctx.developer.id,
          setup: setup,
          node: to_string(node()),
          started_at: started_at
        },
        opts
      )

    ended = %{
      status: :failing,
      stop_reason: "61% of the last ten seconds' requests failed.",
      finished_at: DateTime.add(@started, 18, :second),
      totals: totals(),
      series: [%{"second" => 0, "seconds" => 2, "sent" => 200, "failed" => 60}]
    }

    SimulationRun.record!(run, Map.merge(ended, attrs), opts)
  end

  defp open(ctx, run), do: live(ctx.conn, run_page(ctx.simulation.id, run.id))
  defp run_page(id, run_id), do: "/tests/simulations/#{id}/runs/#{run_id}"

  # The words an element shows, the cells of a row apart.
  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> String.replace("<", " <")
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  test "a run that stopped by itself says why, how far it came and what was sent", ctx do
    {:ok, view, html} = open(ctx, stored_run(ctx))

    assert text(view, "h1") =~ "Run of 2026-12-01 13:41"
    assert text(view, "#run-crumb-1") == "Black Friday orders"
    assert text(view, "#run-status") == "Stopped by itself"
    assert text(view, "#run-started") == "Started by Kim in Saved, ended after 18 seconds"
    assert text(view, "#run-ending") =~ "61% of the last ten seconds' requests failed"
    assert text(view, "#run-ending") =~ "60 answered 503 Service Unavailable"
    assert text(view, "#figure-time") == "Time 18 seconds of 10 minutes Ended 2026-12-01 13:41"
    assert text(view, "#figure-sent") =~ "200 of 12,000"
    assert text(view, "#figure-pace") == "Pace On time 95 of 100 left within 1.9 ms of their time"
    refute has_element?(view, "#run-stop")
    refute has_element?(view, "#run-recorder")

    assert text(view, "#run-chart") =~ "Requests sent every 10 seconds"
    assert has_element?(view, ~s(#run-chart svg[role=img][aria-label*="200 sent, 60 failed"]))

    # The setup's order, not the totals'.
    assert text(view, "#sent-0") =~ "Create order POST shop.example.com 60 answered 503"
    assert text(view, "#sent-0") =~ "6,000 100 60 48 ms 1.2 s"
    assert text(view, "#sent-1") =~ "Check stock"
    assert text(view, "#sent-2") =~ "Create invoice POST Volume ×0, not sent 0 0 0 – –"
    refute has_element?(view, "#sent-2-requests")

    assert text(view, "#answer-0") =~ "pay.example.com Mock 40 0"
    assert text(view, "#answer-1") =~ "No rule A pipeline 200"
    refute html =~ "not-to-be-shown"
    refute html =~ "/orders?"
  end

  test "the sidebar has the simulation's sections and its latest runs", ctx do
    old = stored_run(ctx)
    for n <- 1..9, do: stored_run(ctx, %{}, DateTime.add(@started, n, :hour))
    {:ok, view, _html} = open(ctx, old)

    assert has_element?(view, "#simulation-nav-runs[aria-current]")
    # An older run than those listed is there too, as the one shown.
    assert has_element?(view, "#simulation-latest-#{old.id}[aria-current=page]", "200 sent")

    view |> element("#simulation-nav-setup") |> render_click()
    assert_redirect(view, "/tests/simulations/#{ctx.simulation.id}")
  end

  test "a run that played a recorded window says so, with the recorded times", ctx do
    window = %{
      "from" => "2026-11-30T09:00:00Z",
      "to" => "2026-11-30T10:00:00Z",
      "requests" => 200,
      "calls" => 40,
      "playback_speed" => 2.0,
      "repeat" => 2,
      "rest_volume" => 1.0,
      "rest_answer" => "recorded",
      "rest_time_factor" => 0.5
    }

    recorded = %{"id" => "shop", "kind" => "recorded", "host_pattern" => "shop.example.com"}

    setup =
      ctx.simulation
      |> setup_of()
      |> Map.merge(%{"window" => window, "duration_seconds" => 3600})
      |> Map.update!("sent", &(&1 ++ [recorded]))

    rows = [
      %{
        "id" => "shop",
        "planned" => 150,
        "sent" => 150,
        "failed" => 0,
        "left_out" => 5,
        "p50_ms" => 80.0,
        "p95_ms" => 900.0,
        "recorded_p50_ms" => 40.0,
        "recorded_p95_ms" => 700.0,
        "sent_to" => [%{"method" => "POST", "host" => "shop.example.com", "calls" => 150}]
      },
      %{"id" => "rest", "planned" => 50, "sent" => 50, "failed" => 0, "p50_ms" => 12.0}
    ]

    totals =
      Map.merge(totals(), %{
        "elapsed_s" => 1900,
        "loaded_late" => 2,
        "window_unread" => true,
        "rows" => rows,
        "answers" => [
          %{"answered_by" => "rest", "calls" => 40, "recorded" => 38, "missed" => 2}
        ]
      })

    run = stored_run(ctx, %{setup: setup, totals: totals})
    {:ok, view, _html} = open(ctx, run)

    assert text(view, "#run-playback") == "Pass 2 of 2. Playback ×2"
    assert has_element?(view, "#run-window-unread")
    assert text(view, "#figure-pace") =~ "2 requests were handed over late by the loader"

    assert has_element?(view, "#run-sent-table th", "Median, recorded to now")
    assert has_element?(view, "#run-sent-table th", "Slowest 5%, recorded to now")
    shop = text(view, "#sent-3")
    assert shop =~ "Recorded requests to shop.example.com"
    assert shop =~ "5 left out"
    assert shop =~ "40 ms → recorded, now 80 ms"
    assert shop =~ "700 ms → recorded, now 900 ms"
    assert text(view, "#sent-4") =~ "Everything else"

    answers = text(view, "#run-answers-table")
    assert answers =~ "Everything else Recorded answers"
    assert answers =~ "×0.5 the recorded time"
    assert answers =~ "2 calls had no recorded answer"

    view |> form("#run-filter", %{"only_slower" => "true"}) |> render_change()
    assert has_element?(view, "#sent-3")
    refute has_element?(view, "#sent-4")
    refute has_element?(view, "#sent-0")
    assert has_element?(view, "#run-answers-none")
  end

  test "a run without a window has neither the recorded times nor their filter", ctx do
    {:ok, view, _html} = open(ctx, stored_run(ctx))
    refute has_element?(view, "#run-playback")
    refute has_element?(view, "#run-window-unread")
    refute has_element?(view, "#run-filter-slower")
    refute has_element?(view, "#run-sent-table th", "recorded to now")
  end

  defp sent_from(lost_at_s \\ nil) do
    [
      %{"node" => "load1@10.0.0.5", "load_node" => true, "sent" => 1200, "lost_at_s" => nil},
      %{"node" => "load2@10.0.0.6", "load_node" => true, "sent" => 800, "lost_at_s" => lost_at_s}
    ]
  end

  test "a run the proxy node sent, and one from before load nodes, name no nodes", ctx do
    {:ok, view, _html} = open(ctx, stored_run(ctx))
    refute has_element?(view, "#simulation-run-sent-from")

    own = [
      %{"node" => to_string(node()), "load_node" => false, "sent" => 200, "lost_at_s" => nil}
    ]

    run = stored_run(ctx, %{totals: Map.put(totals(), "sent_from", own)})
    {:ok, view, _html} = open(ctx, run)
    refute has_element?(view, "#simulation-run-sent-from")
    refute has_element?(view, "#run-started", "load node")
  end

  test "a run that load nodes sent says what each sent", ctx do
    run = stored_run(ctx, %{totals: Map.put(totals(), "sent_from", sent_from())})
    {:ok, view, _html} = open(ctx, run)

    assert has_element?(view, "#simulation-run-sent-from")
    assert text(view, "#simulation-run-sent-from-0") == "load1@10.0.0.5 1,200 Done"
    assert text(view, "#simulation-run-sent-from-1") == "load2@10.0.0.6 800 Done"
    refute has_element?(view, "#simulation-run-sent-from-1-lost")
    assert has_element?(view, "#run-started", "from 2 load nodes")
  end

  test "a load node that was lost says at which second", ctx do
    run = stored_run(ctx, %{totals: Map.put(totals(), "sent_from", sent_from(7))})
    {:ok, view, _html} = open(ctx, run)

    assert text(view, "#simulation-run-sent-from-0") == "load1@10.0.0.5 1,200 Done"
    assert has_element?(view, "#simulation-run-sent-from-1-lost", "Lost at second 7")
    refute has_element?(view, "#simulation-run-sent-from-0-lost")
  end

  test "a row opens to what its requests led to, and closes", ctx do
    {:ok, view, _html} = open(ctx, stored_run(ctx))

    refute has_element?(view, "#sent-1-toggle")
    assert has_element?(view, "#sent-0-toggle[aria-expanded=false]")
    view |> element("#sent-0-toggle") |> render_click()

    assert has_element?(view, "#sent-0-toggle[aria-expanded=true]")
    assert text(view, "#sent-0-call-0") =~ "↳ POST pay.example.com Mock 40 0"

    view |> element("#sent-0-toggle") |> render_click()
    refute has_element?(view, "#sent-0-call-0")

    assert render_hook(view, "toggle", %{"row" => "no such row"})
    assert render_hook(view, "toggle", %{})
  end

  test "the filter narrows both tables", ctx do
    {:ok, view, _html} = open(ctx, stored_run(ctx))

    view |> form("#run-filter", %{"text" => "stock"}) |> render_change()
    refute has_element?(view, "#sent-0")
    assert has_element?(view, "#sent-1")

    view |> form("#run-filter", %{"text" => "pay.example"}) |> render_change()
    assert has_element?(view, "#sent-0")
    assert has_element?(view, "#answer-0")
    refute has_element?(view, "#answer-1")

    view |> form("#run-filter", %{"text" => "", "only_failed" => "true"}) |> render_change()
    assert has_element?(view, "#sent-0")
    refute has_element?(view, "#sent-1")
    assert has_element?(view, "#run-answers-none")

    view |> form("#run-filter", %{"text" => "nothing like it"}) |> render_change()
    assert has_element?(view, "#run-sent-none", "Nothing that was sent matches the filter.")
  end

  test "Requests opens the monitor on the row's requests, in the run's own time", ctx do
    # Longer ago than the hour the monitor shows by itself.
    at = DateTime.add(DateTime.utc_now(), -3, :hour)
    run = stored_run(ctx, %{finished_at: DateTime.add(at, 18, :second)}, at)

    [create, stock, _another_run] =
      for {method, run_id} <- [{"POST", run.id}, {"GET", run.id}, {"POST", Ecto.UUID.generate()}] do
        exchange(ctx, method, run_id, DateTime.add(at, 5, :second))
      end

    assert shown_by(ctx, run, "#sent-0-requests") == [create.id]
    assert Enum.sort(shown_by(ctx, run, "#run-monitor")) == Enum.sort([create.id, stock.id])
  end

  # Its id holds its time, which the monitor's range goes by.
  defp exchange(ctx, method, run_id, at) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      method: method,
      url: "http://shop.example.com:80/orders",
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      direction: :forward,
      simulation_run_id: run_id,
      requested_at: at,
      responded_at: at
    })
    |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  defp shown_by(ctx, run, link) do
    {:ok, view, _html} = open(ctx, run)
    {:error, {:live_redirect, %{to: to}}} = view |> element(link) |> render_click()
    {:ok, monitor, _html} = live(ctx.conn, to)
    render_async(monitor, 5_000)
    visible_row_ids(monitor, "#http-exchanges-stream")
  end

  test "a run stored without what its rows led to", ctx do
    totals =
      totals()
      |> Map.delete("answers")
      |> Map.update!("rows", fn rows -> Enum.map(rows, &Map.drop(&1, ["sent_to", "led_to"])) end)

    {:ok, view, _html} = open(ctx, stored_run(ctx, %{totals: totals}))

    assert text(view, "#sent-0") =~ "Create order POST 60 answered 503"
    refute has_element?(view, "#sent-0-toggle")
    assert text(view, "#answer-0") =~ "pay.example.com Mock 0 0"
  end

  test "an interrupted run that never wrote a result, and the recorder's holds", ctx do
    interrupted = %{
      status: :interrupted,
      stop_reason: "The node it ran on stopped.",
      totals: %{},
      series: []
    }

    {:ok, view, _html} = open(ctx, stored_run(ctx, interrupted))
    assert text(view, "#run-ending") =~ "Interrupted: the node it ran on stopped"
    assert text(view, "#figure-time") =~ "0 seconds of 10 minutes"

    held = %{
      totals:
        Map.put(totals(), "held_by_recorder", [
          %{"name" => "exchange", "held" => 3, "held_ms" => 1200}
        ]),
      series: [%{"second" => 182, "seconds" => 2, "sent" => 1, "recorder_held_ms" => 1200}]
    }

    {:ok, view, _html} = open(ctx, stored_run(ctx, held))
    assert text(view, "#run-recorder") =~ "held connections back for 1.2 seconds in minute 4"
  end

  test "a run is found under its own simulation and in its own tenant only", ctx do
    run = stored_run(ctx)
    other = simulation(ctx, %{send_rows: [], answer_rules: []})

    elsewhere = simulating()
    stranger = MaskingFixtures.member(elsewhere.tenant, "tenant_admin")

    for {conn, path} <- [
          {ctx.conn, run_page(other.id, run.id)},
          {ctx.conn, run_page(ctx.simulation.id, Ecto.UUID.generate())},
          {ctx.conn, run_page("not-an-id", run.id)},
          {ctx.conn, run_page(ctx.simulation.id, "0123456789abcdef")},
          {log_in_user(build_conn(), stranger), run_page(ctx.simulation.id, run.id)}
        ] do
      assert {:error, {:live_redirect, %{to: "/tests" <> _, flash: flash}}} = live(conn, path)
      assert flash["error"] == "There is no such run in this tenant."
    end
  end

  test "a log viewer is refused, and so is one who became one under the open page", ctx do
    run = stored_run(ctx)
    viewer = MaskingFixtures.member(ctx.tenant, "log_viewer")

    assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} =
             live(log_in_user(build_conn(), viewer), run_page(ctx.simulation.id, run.id))

    assert message =~ "permission"

    {:ok, view, _html} = open(ctx, run)
    switch_simulator(ctx.tenant, false)
    assert view |> element("#run-again") |> render_click() =~ "turned off for this tenant"

    assert {:ok, [_only]} =
             SimulationRun.list_for(ctx.simulation.id,
               actor: ctx.developer,
               tenant: ctx.tenant.id
             )
  end

  test "Run again says what keeps the simulation from starting", ctx do
    {:ok, view, _html} = open(ctx, stored_run(ctx))
    Ash.update!(ctx.simulation, %{send_rows: []}, actor: ctx.developer, tenant: ctx.tenant.id)

    view |> element("#run-again") |> render_click()
    assert text(view, "#run-refused") =~ "Not started Nothing would be sent"
  end

  test "a running run follows the results it is sent, keeps what is open, and ends", ctx do
    run =
      stored_run(ctx, %{
        status: :running,
        stop_reason: nil,
        finished_at: nil,
        totals: %{},
        series: []
      })

    {:ok, view, _html} = open(ctx, run)
    assert text(view, "#run-status") == "Running"
    assert text(view, "#run-sent") =~ "What was sent"

    result = %{status: :running, stop_reason: nil, finished_at: nil, totals: totals(), series: []}
    Simulator.announce(run.id, result)
    view |> element("#sent-0-toggle") |> render_click()
    view |> form("#run-filter", %{"text" => "create"}) |> render_change()

    Simulator.announce(run.id, put_in(result.totals["sent"], 300))
    assert text(view, "#run-figures") =~ "Sent so far 300 of 12,000"
    assert has_element?(view, "#sent-0-call-0")
    refute has_element?(view, "#sent-1")
    assert has_element?(view, ~s(#run-filter-text[value="create"]))

    Simulator.announce(run.id, %{
      result
      | status: :stopped,
        stop_reason: "Stopped by Kim.",
        finished_at: DateTime.utc_now()
    })

    assert text(view, "#run-status") == "Stopped by Kim"
    refute has_element?(view, "#run-stop")
    assert has_element?(view, "#run-again")

    # One that was on its way when the run ended changes nothing.
    send(view.pid, {:simulation_run, run.id, result})
    assert text(view, "#run-status") == "Stopped by Kim"
  end

  test "a running run that goes quiet is read again", ctx do
    attrs = %{status: :running, stop_reason: nil, finished_at: nil}
    run = stored_run(ctx, attrs)
    {:ok, view, _html} = open(ctx, run)

    SimulationRun.record!(
      run,
      %{
        status: :interrupted,
        stop_reason: "The node it ran on stopped.",
        finished_at: DateTime.utc_now()
      },
      actor: SystemActor.new(),
      tenant: ctx.tenant.id
    )

    # As if the quiet time had passed.
    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.assigns.heard_at, &(&1 - 20_000))
    end)

    send(view.pid, :quiet?)
    assert text(view, "#run-status") == "Interrupted"
  end

  test "a running run that cannot be read stays on the page until it can", ctx do
    {:ok, view, _html} =
      open(ctx, stored_run(ctx, %{status: :running, stop_reason: nil, finished_at: nil}))

    # No tenant's id, so the read itself fails.
    quiet = fn tenant_id ->
      :sys.replace_state(view.pid, fn state ->
        state = put_in(state.socket.assigns.tenant_id, tenant_id)
        update_in(state.socket.assigns.heard_at, &(&1 - 20_000))
      end)

      send(view.pid, :quiet?)
    end

    quiet.("unreadable")
    assert text(view, "#run-unread") =~ "tries again"
    assert has_element?(view, "#run-stop")

    quiet.(ctx.tenant.id)
    refute has_element?(view, "#run-unread")
    assert has_element?(view, "#run-stop")
  end

  test "Stop of a run no process has says so", ctx do
    run = stored_run(ctx, %{status: :running, stop_reason: nil, finished_at: nil})
    {:ok, view, _html} = open(ctx, run)
    view |> element("#run-stop") |> render_click()
    assert text(view, "#run-refused") =~ "Not stopped"
  end
end
