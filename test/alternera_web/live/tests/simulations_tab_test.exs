defmodule AlterneraWeb.Tests.SimulationsTabTest do
  @moduledoc """
  The Tests page's Simulations tab: what it says of each simulation and its
  last run, how it follows one that goes, and who may open, copy and delete.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.SimulatorFixtures
  import Phoenix.LiveViewTest

  alias Alternera.MaskingFixtures
  alias Alternera.SystemActor
  alias Alternera.TestHelpers
  alias Alternera.Testing.Environment
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.SimulationRun
  alias AlterneraWeb.Tests.SimulationsTab
  alias Phoenix.LiveView.Debug

  @path "/tests?tests_tab=simulations"
  @off "The simulator is turned off for this tenant."
  @gone "That simulation is gone."
  @notify_timeout 5_000

  setup %{conn: conn} do
    tenant = switch_simulator(TestHelpers.create_tenant(), true)
    developer = MaskingFixtures.member(tenant, "developer")
    %{conn: TestHelpers.log_in_user(conn, developer), tenant: tenant, developer: developer}
  end

  defp open_tab(ctx) do
    {:ok, view, _html} = live(ctx.conn, @path)
    view
  end

  defp stored(tenant), do: Simulation.list!(actor: SystemActor.new(), tenant: tenant.id)

  defp row(simulation), do: "#simulations-table [data-row-id='#{simulation.id}']"

  # A run's row as the simulator writes it, with nothing sent.
  defp run(ctx, simulation, attrs) do
    {ended, attrs} = Map.split(attrs, [:status, :stop_reason, :finished_at])

    run =
      SimulationRun.create!(
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            simulation_id: simulation.id,
            setup: %{"duration_seconds" => 600},
            node: "test",
            started_at: DateTime.utc_now(),
            totals: %{"elapsed_s" => 0, "sent" => 0, "failed" => 0}
          },
          attrs
        ),
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )

    if ended == %{}, do: run, else: record(run, ended)
  end

  defp record(run, attrs),
    do: SimulationRun.record!(run, attrs, actor: SystemActor.new(), tenant: run.tenant_id)

  defp last_run(view, simulation, text),
    do: has_element?(view, "#simulation-last-run-#{simulation.id}", text)

  # What the timer sends, without its five seconds.
  defp refresh(view) do
    Phoenix.LiveView.send_update(view.pid, SimulationsTab, id: "simulations-tab", refresh: true)
    render(view)
  end

  defp waits?(view) do
    {:ok, components} = Debug.live_components(view.pid)
    Enum.find(components, &(&1.module == SimulationsTab)).assigns.refresh_waits?
  end

  # An event as a client would push it by hand, whatever the page shows.
  defp forge(view, event, params),
    do: view |> with_target("#simulations-tab") |> render_click(event, params)

  defp assert_error(view, message),
    do:
      assert_push_event(
        view,
        "notification",
        %{type: "error", message: ^message},
        @notify_timeout
      )

  test "says there are none, and leads to a new one", ctx do
    view = open_tab(ctx)
    assert has_element?(view, "#simulations-empty", "No simulations")
    refute has_element?(view, "#simulations-table")

    view |> element("#new-simulation") |> render_click()
    assert_redirect(view, "/tests/simulations/new")
  end

  test "keeps its rows when they cannot be read, and tries again", ctx do
    simulation = simulation(ctx, %{name: "Orders"})
    view = open_tab(ctx)
    refute waits?(view)

    be = fn user ->
      Phoenix.LiveView.send_update(view.pid, SimulationsTab,
        id: "simulations-tab",
        current_user: user
      )
    end

    # No user's id, so the read itself fails.
    be.(%{ctx.developer | id: "unreadable"})
    refresh(view)
    assert has_element?(view, "#simulations-error")
    assert has_element?(view, row(simulation))
    assert waits?(view)

    be.(ctx.developer)
    refresh(view)
    refute has_element?(view, "#simulations-error")
    assert has_element?(view, row(simulation))
    refute waits?(view)
  end

  test "keeps the tenant of a tab opened for another tenant", ctx do
    {:ok, view, _html} = live(ctx.conn, @path <> "&tenant_id=#{ctx.tenant.id}")

    view |> element("#new-simulation") |> render_click()
    assert_redirect(view, "/tests/simulations/new?tenant_id=#{ctx.tenant.id}")
  end

  test "lists what each sends, for how long and in which environment", ctx do
    saved = saved_request(ctx, "https://api.example.com/orders?token=s3cr3t")

    qa =
      Ash.create!(Environment, %{tenant_id: ctx.tenant.id, name: "QA"},
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )

    full =
      simulation(ctx, %{
        name: "Black Friday orders",
        duration_seconds: 600,
        environment_id: qa.id,
        send_rows: [
          send_row(saved, %{"id" => "a", "rate" => 120, "per" => "minute"}),
          send_row(saved, %{"id" => "b", "rate" => 60, "per" => "minute", "volume" => 8.3})
        ],
        answer_rules: [rule("r", "real")]
      })

    empty = simulation(ctx, %{name: "Empty", duration_seconds: 5400})
    mocked = simulation(ctx, %{name: "Mocked", rest_mock_ids: [mock(ctx).id]})
    other = TestHelpers.create_tenant()

    foreign =
      simulation(%{ctx | tenant: other, developer: SystemActor.new()}, %{name: "Elsewhere"})

    view = open_tab(ctx)

    assert has_element?(view, row(full), "Black Friday orders")
    assert has_element?(view, "#simulation-holds-#{full.id}", "2 requests, 1 answer rule")
    assert has_element?(view, "#simulation-environment-#{full.id}", "QA")
    assert has_element?(view, "#simulation-sends-#{full.id}", "10.3 a second")
    assert has_element?(view, "#simulation-runs-for-#{full.id}", "10 minutes")

    assert has_element?(view, "#simulation-holds-#{empty.id}", "0 requests, no answer rules")
    assert has_element?(view, "#simulation-environment-#{empty.id}", "Saved")
    assert has_element?(view, "#simulation-sends-#{empty.id}", "Nothing")
    assert has_element?(view, "#simulation-runs-for-#{empty.id}", "1 hour 30 minutes")
    assert has_element?(view, "#simulation-holds-#{mocked.id}", "0 requests, only mocks")

    refute has_element?(view, row(foreign))
    refute has_element?(view, "#simulations-tab", "s3cr3t")
  end

  test "says how the newest run of each went", ctx do
    yesterday = DateTime.add(DateTime.utc_now(), -1, :day)
    going = simulation(ctx, %{name: "Going", duration_seconds: 60})
    failing = simulation(ctx, %{name: "Failing"})
    fresh = simulation(ctx, %{name: "Fresh"})

    # The length is the run's own: the simulation has another since.
    run = run(ctx, going, %{totals: %{"elapsed_s" => 330, "sent" => 10, "failed" => 0}})

    run(ctx, failing, %{
      started_at: DateTime.add(yesterday, -1, :hour),
      status: :finished,
      finished_at: yesterday
    })

    ended =
      run(ctx, failing, %{
        started_at: yesterday,
        totals: %{"sent" => 6200, "failed" => 3534},
        status: :failing,
        finished_at: yesterday
      })

    view = open_tab(ctx)

    assert last_run(view, going, "Running")
    assert last_run(view, going, "5 of 10 minutes")

    assert has_element?(
             view,
             "a#simulation-run-#{going.id}[href='/tests/simulations/#{going.id}/runs/#{run.id}']",
             "Watch"
           )

    assert last_run(view, failing, "Stopped by itself")

    assert last_run(
             view,
             failing,
             "Yesterday #{Calendar.strftime(yesterday, "%H:%M")}, 3,534 of 6,200 failed"
           )

    assert has_element?(
             view,
             "#simulation-run-#{failing.id}[href$='/runs/#{ended.id}']",
             "Last run"
           )

    assert last_run(view, fresh, "Not run yet")
    assert last_run(view, fresh, "Created today by")
    refute has_element?(view, "#simulation-run-#{fresh.id}")
  end

  test "follows a run that goes with one timer, and stops when it is over", ctx do
    simulation = simulation(ctx, %{})
    view = open_tab(ctx)
    refute waits?(view)

    run = run(ctx, simulation, %{})
    forge(view, "refresh", %{})
    assert waits?(view)
    forge(view, "refresh", %{})
    assert last_run(view, simulation, "0 of 10 minutes")

    record(run, %{totals: %{"elapsed_s" => 125}})
    refresh(view)
    assert last_run(view, simulation, "2 of 10 minutes")
    assert waits?(view)

    # The real timer: nobody asks for the list again.
    record(run, %{status: :finished, finished_at: DateTime.utc_now()})

    TestHelpers.assert_eventually(
      fn -> assert last_run(view, simulation, "Finished") end,
      timeout: 10_000
    )

    refute waits?(view)
  end

  test "finds by name, and clears", ctx do
    orders = simulation(ctx, %{name: "Black Friday orders"})
    stock = simulation(ctx, %{name: "Stock lookups"})
    view = open_tab(ctx)
    form = element(view, "#simulations-filter-form")

    render_change(form, %{"find" => " FRIDAY "})
    assert has_element?(view, row(orders))
    refute has_element?(view, row(stock))

    forge(view, "clear_filters", %{})
    assert has_element?(view, row(stock))
  end

  test "a row and its menu open the simulation", ctx do
    simulation = simulation(ctx, %{})

    for selector <- [
          row(simulation) <> " .main-row-content",
          "#simulation-open-#{simulation.id}"
        ] do
      view = open_tab(ctx)
      view |> element(selector) |> render_click()
      assert_redirect(view, "/tests/simulations/#{simulation.id}")
    end
  end

  test "says of a simulation with a recorded window which one, in a few words", ctx do
    plain = simulation(ctx, %{name: "Plain"})

    window = fn name, recording ->
      Simulation.record_window!(
        simulation(ctx, %{name: name, playback_speed: 2.0, repeat: 3}),
        %{
          recorded_from: ~U[2020-12-22 09:00:00.000000Z],
          recorded_to: ~U[2020-12-22 10:00:00.000000Z],
          recording: recording
        },
        actor: SystemActor.new(),
        tenant: ctx.tenant.id
      )
    end

    ready = window.("Ready", %{"status" => "ready", "requests" => 5, "calls" => 0})
    copying = window.("Copying", %{"status" => "copying"})
    failed = window.("Failed", %{"status" => "failed", "error" => "It failed."})
    view = open_tab(ctx)

    refute has_element?(view, "#simulation-window-#{plain.id}")
    assert has_element?(view, "#simulation-sends-#{plain.id}", "Nothing")
    assert has_element?(view, "#simulation-sends-#{ready.id}", "Recorded traffic")

    assert has_element?(
             view,
             "#simulation-window-#{ready.id}",
             "Recorded window: 22 Dec 2020, 09:00 to 10:00"
           )

    assert has_element?(view, "#simulation-window-#{copying.id}", "being copied")
    assert has_element?(view, "#simulation-window-#{failed.id}", "not copied")

    # A copy takes how the window is played, not the window.
    view |> element("#simulation-copy-#{ready.id}") |> render_click()
    copy = Enum.find(stored(ctx.tenant), &(&1.name == "Ready (copy)"))
    assert %{playback_speed: 2.0, repeat: 3, recorded_from: nil, recording: %{}} = copy
  end

  test "copies one under a free name, and opens the copy", ctx do
    saved = saved_request(ctx, "https://api.example.com/orders")

    simulation =
      simulation(ctx, %{
        name: "Orders",
        duration_seconds: 90,
        send_rows: [send_row(saved)],
        allowed_steps: ["p/s"],
        stop_at_failed_percent: 20
      })

    for name <- ["Orders (copy)", "Orders (copy 2)"] do
      view = open_tab(ctx)
      view |> element("#simulation-copy-#{simulation.id}") |> render_click()
      copy = Enum.find(stored(ctx.tenant), &(&1.name == name))
      assert_redirect(view, "/tests/simulations/#{copy.id}")

      fields = [:duration_seconds, :send_rows, :allowed_steps, :stop_at_failed_percent]
      assert Map.take(copy, fields) == Map.take(simulation, fields)
      assert copy.created_by_id == ctx.developer.id
    end
  end

  test "deletes one, told that its results go too", ctx do
    simulation = simulation(ctx, %{})
    kept = simulation(ctx, %{})
    run(ctx, simulation, %{status: :finished, finished_at: DateTime.utc_now()})
    view = open_tab(ctx)

    view
    |> element("#simulation-delete-#{simulation.id}[data-confirm*='results of its runs']")
    |> render_click()

    refute has_element?(view, row(simulation))
    assert Enum.map(stored(ctx.tenant), & &1.id) == [kept.id]
  end

  test "who became a log_viewer under an open tab opens, copies and deletes nothing", ctx do
    simulation = simulation(ctx, %{})
    view = open_tab(ctx)
    MaskingFixtures.set_role_unannounced(ctx.developer, ctx.tenant, "log_viewer")

    for {event, what} <- [
          {"new_simulation", "create"},
          {"open_simulation", "open"},
          {"copy_simulation", "copy"},
          {"delete_simulation", "delete"}
        ] do
      forge(view, event, %{"id" => simulation.id})
      assert_error(view, "You don't have permission to #{what} a simulation")
    end

    refute has_element?(view, "#simulation-delete-#{simulation.id}")
    assert [_kept] = stored(ctx.tenant)
  end

  test "another tenant's simulation is not opened, copied or deleted", ctx do
    other = TestHelpers.create_tenant()
    foreign = simulation(%{ctx | tenant: other, developer: SystemActor.new()}, %{})
    view = open_tab(ctx)

    for id <- [foreign.id, "not-an-id"],
        event <- ["open_simulation", "copy_simulation", "delete_simulation"] do
      forge(view, event, %{"id" => id})
      assert_error(view, @gone)
    end

    assert stored(ctx.tenant) == []
    assert [_kept] = stored(other)
  end

  test "with the simulator turned off under the open tab, it says so and does nothing", ctx do
    simulation = simulation(ctx, %{})
    view = open_tab(ctx)
    switch_simulator(ctx.tenant, false)

    for event <- ["open_simulation", "copy_simulation", "delete_simulation"] do
      forge(view, event, %{"id" => simulation.id})
      assert_error(view, @off)
    end

    assert has_element?(view, "#simulations-turned-off", "Its simulations are kept")
    refute has_element?(view, "#simulations-table")
    assert [_kept] = stored(ctx.tenant)
  end
end
