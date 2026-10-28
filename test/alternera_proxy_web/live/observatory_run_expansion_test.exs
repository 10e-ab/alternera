defmodule AlterneraProxyWeb.ObservatoryRunExpansionTest do
  @moduledoc """
  Expanding a load run renders the server-telemetry section from the run's
  stored `server_metrics`.

  Pins the crash that made EVERY load run unopenable: the "db" slice of
  `PerformanceMetrics.get_metrics_summary/0` carries plain counters
  (queue timeouts) and a folded gauge (min/avg/max) alongside the timing
  summaries, and the percentile table indexed all of them with
  `stats["count"]` — `Access.get(0, "count", nil)` raised a
  FunctionClauseError that took the whole LiveView down, so the row just
  collapsed again with no details.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Observatory.TestRun

  # The shape `get_metrics_summary/0` returns today (033/035).
  @server_metrics %{
    "timing" => %{
      "total_request" => %{
        "count" => 120,
        "avg" => 1500.0,
        "p50" => 1200,
        "p95" => 3000,
        "p99" => 4000,
        "max" => 9000
      },
      "checkout" => nil
    },
    "db" => %{
      "queue_time" => %{
        "count" => 40,
        "avg" => 900.0,
        "p50" => 800,
        "p95" => 1500,
        "p99" => 1800,
        "max" => 2500
      },
      "traffic_queue_time" => nil,
      "main_queue_timeouts" => 0,
      "traffic_queue_timeouts" => 2,
      "traffic_pool_queue" => %{"min" => 0, "avg" => 1.25, "max" => 7}
    }
  }

  setup %{conn: conn} do
    features = Application.get_env(:alternera_proxy, :features, %{})

    AlterneraProxy.Licensing.put_test_override(
      :features,
      Map.put(features, :observatory_enabled, true)
    )

    tenant = create_tenant(%{name: "Obs Tenant #{System.unique_integer([:positive])}"})

    admin =
      create_user(%{
        email: "obs_expand_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        is_super_admin: true
      })

    {:ok, conn: log_in_user(conn, admin)}
  end

  test "a load run with counter and gauge entries under \"db\" expands", %{conn: conn} do
    run = create_completed_load_run!(@server_metrics)

    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    html =
      view
      |> element("[data-row-id='#{run.id}'] .main-row-content")
      |> render_click()

    # The timing summaries still render as percentile rows...
    assert html =~ "Main Repo Queue"
    # ...and the counters/gauge the table cannot represent get their own lines
    # instead of crashing it.
    assert html =~ "Traffic pool checkout timeouts"
    assert html =~ "Traffic pool queue (min/avg/max)"

    # A crashed LiveView would have been replaced by a fresh mount, losing the
    # expansion entirely.
    assert render(view) =~ "Traffic pool queue (min/avg/max)"
  end

  test "a :run_created broadcast for someone else's run leaves the expansion open", %{conn: conn} do
    # `observatory:runs` is one global topic and the handler's fallback for a
    # run it cannot see is a full `reload_stream/2`. That reload used to reset
    # `expanded_ids`/`expanded_data`, so any run created anywhere shut every
    # open row — in the app, and across async tests, where a `TestWorker` call
    # in one test collapsed the expansions of every other test's ObservatoryLive.
    run = create_completed_load_run!(@server_metrics)

    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    view
    |> element("[data-row-id='#{run.id}'] .main-row-content")
    |> render_click()

    assert render(view) =~ "Traffic pool queue (min/avg/max)"

    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      "observatory:runs",
      {:run_created, Ecto.UUID.generate()}
    )

    # Round-trip the LiveView so the broadcast is handled before we re-render.
    _ = :sys.get_state(view.pid)

    assert render(view) =~ "Traffic pool queue (min/avg/max)"
  end

  test "a run whose db slice holds nothing renderable still expands", %{conn: conn} do
    run = create_completed_load_run!(%{"db" => %{}, "timing" => %{}})

    {:ok, view, _html} = live(conn, "/observatory?tab=load")

    view
    |> element("[data-row-id='#{run.id}'] .main-row-content")
    |> render_click()

    assert Process.alive?(view.pid)
  end

  defp create_completed_load_run!(server_metrics) do
    actor = AlterneraProxy.SystemActor.new()

    run =
      TestRun
      |> Ash.Changeset.for_create(
        :create,
        %{type: :load, trigger: "manual", protocol: "http", payload: "small"},
        actor: actor
      )
      |> Ash.create!()

    run
    |> Ash.Changeset.for_update(
      :complete,
      %{
        status: :passed,
        finished_at: DateTime.utc_now(),
        total_tests: 5,
        passed_count: 5,
        failed_count: 0,
        server_metrics: server_metrics
      },
      actor: actor
    )
    |> Ash.update!()
  end
end
