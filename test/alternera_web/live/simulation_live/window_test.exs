defmodule AlterneraWeb.SimulationLive.WindowTest do
  @moduledoc """
  A simulation's page with a recorded window: copying one, the rows that say
  what of it is sent, the recorded answers, what the rows and rules mean for
  each call, and what cannot be sent.

  async: false: the copy is a task of the application's, which reaches the
  test's data in shared sandbox mode only.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers, only: [log_in_user: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.DataRedactor
  alias Alternera.LogLevelHelpers
  alias Alternera.MaskingFixtures
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SystemActor
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulator.Outline
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.UUIDv7TestHelper
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.SimulationLive
  alias AlterneraWeb.SimulationLive.Window
  alias Phoenix.LiveView.Channel

  @unmasked %{mask_headers: [], mask_query_params: [], mask_body_patterns: []}

  setup %{conn: conn} do
    ctx = simulating(@unmasked)
    kim = MaskingFixtures.member(ctx.tenant, "developer", %{name: "Kim"})
    Map.merge(%{ctx | developer: kim}, %{conn: log_in_user(conn, kim)})
  end

  defp open(ctx, id) do
    {:ok, view, _html} = live(ctx.conn, "/tests/simulations/#{id}")
    settle(view)
  end

  defp click(view, selector) do
    view |> element(selector) |> render_click()
    settle(view)
  end

  defp type(view, params) do
    typing(view, params)
    settle(view)
  end

  # Typed, and the outline not waited for.
  defp typing(view, params), do: view |> form("#simulation-form", params) |> render_change()

  # The outline is made by a task of the page's: waits for it, and for the
  # one the page starts after it when the rows changed meanwhile.
  defp settle(view) do
    render_async(view, 5_000)
    if tasks(view) == [], do: view, else: settle(view)
  end

  defp tasks(view) do
    {:ok, pids} = Channel.async_pids(view.pid)
    pids
  end

  # Every outline asked for from here on tells the test, and waits for its
  # word: `:make` or `:fail`. Set for the whole node, which a test that is
  # not async may do.
  defp hold_outlines do
    test = self()

    Application.put_env(:alternera, :simulation_outline_maker, fn asked ->
      send(test, {:outline_asked, self(), asked})

      receive do
        :make -> Outline.build(asked)
        :fail -> raise "no outline"
      end
    end)

    on_exit(fn -> Application.delete_env(:alternera, :simulation_outline_maker) end)
  end

  defp save(view), do: view |> form("#simulation-form", %{}) |> render_submit()

  defp stored(ctx, simulation),
    do: Ash.get!(Simulation, simulation.id, actor: ctx.developer, tenant: ctx.tenant.id)

  # Recorded traffic of the tenant from three minutes ago, 20 ms apart, and
  # the whole minutes around it, as the page's two fields hold them. Written
  # as rows: the recorder writes through `TrafficRepo`, whose sandbox
  # transaction the copy's read (through `Repo`) does not see.
  defp record(ctx, exchanges) do
    first = DateTime.add(DateTime.utc_now(), -180, :second)

    for {attrs, index} <- Enum.with_index(exchanges) do
      at = DateTime.add(first, index * 20, :millisecond)

      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            method: "GET",
            direction: :forward,
            status_code: 200,
            response_headers: %{"content-type" => "text/plain"},
            response_text_body: "recorded",
            response_time_us: 40_000,
            client_ip: "127.0.0.1",
            requested_at: at,
            responded_at: at
          },
          attrs
        )
      )
      |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
    end

    from = %{first | second: 0, microsecond: {0, 6}}

    %{
      "from" => FilterHelpers.format_datetime_local(from, "UTC"),
      "to" => FilterHelpers.format_datetime_local(DateTime.add(from, 120, :second), "UTC")
    }
  end

  # An order and the call it led to, tied together by a header, and two
  # requests that cannot be sent as they are.
  defp shop(ctx) do
    order = %{"host" => "shop.example", "x-order" => "7"}

    record(ctx, [
      %{method: "POST", url: "http://shop.example/orders", request_headers: order},
      %{
        url: "http://erp.example/stock",
        request_headers: %{order | "host" => "erp.example"}
      },
      %{
        url: "http://chat.example/socket",
        request_headers: %{"host" => "chat.example", "upgrade" => "websocket"}
      },
      %{
        url: "http://bank.example/accounts",
        request_headers: %{
          "host" => "bank.example",
          "authorization" => DataRedactor.redacted_value()
        }
      }
    ])
  end

  defp copy(view, simulation, window) do
    :ok = Recording.subscribe(simulation.id)
    type(view, %{"window" => window})
    click(view, "#simulation-window-copy")
    id = simulation.id
    assert_receive {:simulation_recording, ^id, %{"status" => "ready"}}, 10_000
    # The page hears it too, a moment before or after.
    eventually(fn -> has_element?(view, "#simulation-window-dates") end)
    settle(view)
  end

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("the page did not follow the copy")
      true -> Process.sleep(20) && eventually(check, attempts - 1)
    end
  end

  defp marked(ctx, simulation, recording) do
    now = DateTime.utc_now()

    Simulation.record_window!(
      simulation,
      %{
        recorded_from: DateTime.add(now, -7200, :second),
        recorded_to: DateTime.add(now, -3600, :second),
        recording: recording
      },
      actor: SystemActor.new(),
      tenant: ctx.tenant.id
    )
  end

  # Set for the whole node, as `hold_outlines/0` is.
  defp load_nodes(names) do
    Application.put_env(:alternera, :simulation_load_nodes, fn -> names end)
    on_exit(fn -> Application.delete_env(:alternera, :simulation_load_nodes) end)
  end

  test "the load nodes are named, and followed as they come and go", ctx do
    load_nodes(["load1@10.0.0.5", "load2@10.0.0.6"])
    view = open(ctx, "new")

    assert has_element?(view, "#simulation-sent-from-count", "Sent from 2 load nodes")
    assert has_element?(view, "#simulation-sent-from-node-0", "load1@10.0.0.5")
    assert has_element?(view, "#simulation-sent-from-node-1", "load2@10.0.0.6")
    refute has_element?(view, "#simulation-sent-from", "this proxy node")

    load_nodes(["load2@10.0.0.6"])
    send(view.pid, :load_nodes)
    assert has_element?(view, "#simulation-sent-from-count", "Sent from 1 load node")
    assert has_element?(view, "#simulation-sent-from-node-0", "load2@10.0.0.6")
    refute has_element?(view, "#simulation-sent-from-node-1")

    load_nodes([])
    send(view.pid, :load_nodes)
    assert has_element?(view, "#simulation-sent-from", "Sent from this proxy node.")
    refute has_element?(view, "#simulation-sent-from-node-0")
  end

  test "a simulation not saved yet has no window to copy", ctx do
    view = open(ctx, "new")
    assert has_element?(view, "#simulation-window-unsaved")
    refute has_element?(view, "#simulation-window-copy")
    refute has_element?(view, "#simulation-recorded")
    assert has_element?(view, "#simulation-sent", "Each saved request goes out")
  end

  test "a window is copied from the page, and says what it holds", ctx do
    window = shop(ctx)
    simulation = simulation(ctx, %{name: "Orders", correlation_headers: ["X-Order"]})
    view = open(ctx, simulation.id)

    assert has_element?(view, "#simulation-window-copy")
    refute has_element?(view, "#simulation-recorded")
    refute has_element?(view, "#simulation-rest-answer option", "Recorded answers")
    assert has_element?(view, "#simulation-matching", "X-Order")

    copy(view, simulation, window)

    assert has_element?(view, "#simulation-window-counts", "3 requests from clients")
    assert has_element?(view, "#simulation-window-counts", "led to 1 call")
    assert has_element?(view, "#simulation-speed-help", "One pass takes 2 minutes")
    assert has_element?(view, "#simulation-minutes-help", "Not used")

    # The first copy lets the recording answer what no rule matches.
    assert has_element?(view, "#simulation-rest-answer option[value=recorded][selected]")
    assert has_element?(view, "#simulation-rest-factor-means", "As recorded")

    # Everything is sent by Everything else, but what cannot be.
    assert has_element?(view, "#simulation-recorded-rest-recorded", "3")
    assert has_element?(view, "#simulation-recorded-rest-total", "1")
    assert has_element?(view, "#simulation-recorded-rest-total", "2 left out")
    assert has_element?(view, "#simulation-recorded-total", "1 request")
    assert has_element?(view, "#simulation-recorded-total", "in 2 minutes")
    assert has_element?(view, "#simulation-saved-heading")

    # The most frequent first, then by host: the bank's, the chat's, the shop's.
    assert has_element?(view, "#simulation-outline-0", "GET bank.example")
    assert has_element?(view, "#simulation-outline-0", "1 cannot be sent as they are")
    assert has_element?(view, "#simulation-outline-2", "POST shop.example")
    assert has_element?(view, "#simulation-outline-2", "Everything else")
    assert has_element?(view, "#simulation-outline-2", "Sent ×1")
    # What answers the request itself: the rest, from the recording.
    assert has_element?(view, "#simulation-outline-2-answer-0", "Recorded answers")
    assert has_element?(view, "#simulation-outline-2-answer-0", "Everything else")
    refute has_element?(view, "#simulation-outline-2-answer-1")
    assert has_element?(view, "#simulation-outline-2-call-0", "↳ GET erp.example")
    assert has_element?(view, "#simulation-outline-2-call-0", "Recorded answers")
    refute has_element?(view, "#simulation-outline-partial")
    refute render(view) =~ "/orders"

    assert has_element?(
             view,
             "#simulation-window-unsendable",
             "2 recorded requests cannot be sent as they are"
           )

    assert has_element?(view, "#simulation-window-unsendable", "opened a WebSocket")
    assert has_element?(view, "#simulation-window-unsendable", "has redacted values")
    assert has_element?(view, "#simulation-redacted-fields", "header authorization")

    # The copy changed the window alone, so the page can still be saved.
    refute has_element?(view, "#simulation-unsaved-guard")
    save(view)
    refute has_element?(view, "#simulation-problems")
    assert %{rest_answer: "recorded", recording: %{"status" => "ready"}} = stored(ctx, simulation)
  end

  test "a request that is sent shows what answers it", ctx do
    window = shop(ctx)
    simulation = simulation(ctx, %{name: "Orders", correlation_headers: ["X-Order"]})
    view = open(ctx, simulation.id)
    copy(view, simulation, window)

    assert has_element?(view, "#simulation-outline-2-answer-0", "Recorded answers")

    # A rule for the shop's host answers the order itself, not its call.
    click(view, "#simulation-add-rule")
    type(view, %{"rule" => %{"r1" => %{"host" => "shop.example", "answer" => "mock"}}})
    assert has_element?(view, "#simulation-outline-2-answer-0", "Mock")
    assert has_element?(view, "#simulation-outline-2-answer-0", "shop.example")
    refute has_element?(view, "#simulation-outline-2-answer-0", "Recorded answers")
    assert has_element?(view, "#simulation-outline-2-call-0", "Recorded answers")

    # A request that is not sent says nothing about answers.
    type(view, %{"rest" => %{"volume" => "0"}})
    assert has_element?(view, "#simulation-outline-2", "Not sent")
    refute has_element?(view, "#simulation-outline-2-answer-0")
  end

  test "rows of recorded requests, the playback and the recorded answers are saved", ctx do
    window = shop(ctx)
    simulation = simulation(ctx, %{name: "Orders", correlation_headers: ["X-Order"]})
    view = open(ctx, simulation.id)
    copy(view, simulation, window)

    click(view, "#simulation-add-recorded")
    row = "#simulation-recorded-w1"
    assert has_element?(view, "#{row}-editor")
    type(view, %{"recorded" => %{"w1" => %{"host" => "shop.example", "volume" => "2"}}})
    assert has_element?(view, "#{row}-host", "shop.example")
    assert has_element?(view, "#{row}-recorded", "1")
    assert has_element?(view, "#{row}-total", "2")
    assert has_element?(view, "#simulation-outline-2", "shop.example")
    assert has_element?(view, "#simulation-outline-2", "Sent ×2")

    type(view, %{
      "rest" => %{"volume" => "0"},
      "simulation" => %{"speed" => "4", "repeat" => "3"}
    })

    assert has_element?(view, "#simulation-recorded-rest-total", "not sent")
    assert has_element?(view, "#simulation-speed-help", "One pass takes 30 seconds")
    assert has_element?(view, "#simulation-repeat-help", "A run of 1 minute 30 seconds")
    assert has_element?(view, "#simulation-recorded-total", "6 requests")
    assert has_element?(view, "#simulation-recorded-total", "in 1 minute 30 seconds")

    # A condition the order does not meet hands it to Everything else.
    view
    |> element("#{row}-editor-add-condition")
    |> render_change(%{"condition_type" => "method"})

    # The outline is made by a task: without the wait the count is the old one.
    settle(view)

    assert has_element?(view, "#{row}-conditions", "Method")
    assert has_element?(view, "#{row}-recorded", "0")
    assert has_element?(view, "#simulation-recorded-total", "Nothing of the window is sent")
    click(view, "#{row}-edit")
    refute has_element?(view, "#{row}-editor")

    click(view, "#simulation-add-rule")
    rule = "#simulation-rule-r2"
    type(view, %{"rule" => %{"r2" => %{"host" => "erp.example", "answer" => "recorded"}}})
    type(view, %{"rule" => %{"r2" => %{"factor" => "2"}}})
    refute has_element?(view, "#{rule}-factor-means")
    refute has_element?(view, "#{rule}-factor-no-window")
    assert has_element?(view, "#simulation-outline-2-call-0", "erp.example")
    assert has_element?(view, "#simulation-outline-2-call-0", "Recorded answers")
    # Nothing of the window is sent, so no request row says what answers it.
    refute has_element?(view, "#simulation-outline-2-answer-0")

    type(view, %{"rest" => %{"answer" => "mock"}})
    assert has_element?(view, "#simulation-choose-mocks-rest")
    type(view, %{"rest" => %{"answer" => "recorded"}})
    type(view, %{"rest" => %{"factor" => "0"}})
    assert has_element?(view, "#simulation-rest-factor-means", "Answers at once")

    type(view, %{
      "simulation" => %{"sequence_header" => "X-Call", "correlation_headers" => "X-Order, X-Flow"}
    })

    save(view)
    refute has_element?(view, "#simulation-problems")

    assert %{
             playback_speed: 4.0,
             repeat: 3,
             rest_volume: +0.0,
             rest_answer: "recorded",
             rest_time_factor: +0.0,
             sequence_header: "X-Call",
             correlation_headers: ["X-Order", "X-Flow"],
             send_rows: [
               %{
                 "kind" => "recorded",
                 "host_pattern" => "shop.example",
                 "volume" => 2,
                 "conditions" => [%{"type" => "method"}]
               }
             ],
             answer_rules: [
               %{"answer" => "recorded", "host_pattern" => "erp.example", "time_factor" => 2}
             ]
           } = stored(ctx, simulation)

    # Saved and opened again, it is as it was left.
    view = open(ctx, simulation.id)
    assert has_element?(view, "#simulation-recorded-w1-host", "shop.example")
    assert has_element?(view, "#simulation-speed[value='4']")
    refute has_element?(view, "#simulation-unsaved-guard")

    type(view, %{"simulation" => %{"speed" => "0"}, "rest" => %{"factor" => "101"}})
    assert has_element?(view, "#simulation-speed-error", "0.01")
    assert has_element?(view, "#simulation-rest-factor-error", "0 to 100")

    # Without its window, what was set to play it says so.
    type(view, %{"simulation" => %{"speed" => "4"}, "rest" => %{"factor" => "0"}})
    click(view, "#simulation-window-remove")
    assert has_element?(view, "#simulation-window-copy")
    refute has_element?(view, "#simulation-window-dates")
    assert has_element?(view, "#simulation-recorded-no-window")
    assert has_element?(view, "#simulation-rule-r1-factor-no-window")
    # Everything else goes back from the recording: there is none to answer from.
    refute has_element?(view, "#simulation-rest-factor-no-window")
    refute has_element?(view, "#simulation-outline")

    assert %{recorded_from: nil, recording: recording, rest_answer: "mock"} =
             stored(ctx, simulation)

    assert recording == %{}
  end

  test "a change made while the outline is worked out ends with the latest", ctx do
    window = shop(ctx)
    simulation = simulation(ctx, %{name: "Orders", correlation_headers: ["X-Order"]})
    view = open(ctx, simulation.id)
    copy(view, simulation, window)
    click(view, "#simulation-add-recorded")

    row = fn volume ->
      %{"recorded" => %{"w1" => %{"host" => "shop.example", "volume" => volume}}}
    end

    refute has_element?(view, "#simulation-outline-building")

    hold_outlines()
    typing(view, row.("2"))
    assert_receive {:outline_asked, first, %{send_rows: [%{"volume" => 2}]}}
    # The outline it had stays, and says that another is being made.
    assert has_element?(view, "#simulation-outline-building")
    assert has_element?(view, "#simulation-outline-2", "Sent ×1")

    # One task at a time: the newest waits for the one that goes.
    typing(view, row.("3"))
    refute_receive {:outline_asked, _task, _asked}, 50
    assert has_element?(view, "#simulation-outline-building")

    # The first task's answer, of ×2, is let go, and ×3 is asked for.
    send(first, :make)
    assert_receive {:outline_asked, second, %{send_rows: [%{"volume" => 3}]}}
    assert has_element?(view, "#simulation-outline-building")
    assert has_element?(view, "#simulation-outline-2", "Sent ×1")
    refute has_element?(view, "#simulation-outline-2", "Sent ×2")

    send(second, :make)
    settle(view)
    assert has_element?(view, "#simulation-outline-2", "Sent ×3")
    assert has_element?(view, "#simulation-recorded-w1-total", "3")
    refute has_element?(view, "#simulation-outline-building")
    refute_receive {:outline_asked, _task, _asked}, 50
  end

  test "an outline that was not made is logged, and the one before stays", ctx do
    window = shop(ctx)
    simulation = simulation(ctx, %{name: "Orders", correlation_headers: ["X-Order"]})
    view = open(ctx, simulation.id)
    copy(view, simulation, window)
    hold_outlines()
    LogLevelHelpers.raise_module_level(SimulationLive, :error)

    log =
      capture_log(fn ->
        typing(view, %{"rest" => %{"volume" => "2"}})
        assert_receive {:outline_asked, task, _asked}
        send(task, :fail)
        settle(view)
      end)

    assert log =~ "The outline of simulation #{simulation.id} was not made"
    assert log =~ "no outline"
    assert has_element?(view, "#simulation-outline-failed")
    assert has_element?(view, "#simulation-outline-2", "Sent ×1")
    refute has_element?(view, "#simulation-outline-building")

    # What it could not make is not asked for again until something changes.
    typing(view, %{"simulation" => %{"name" => "Orders again"}})
    refute_receive {:outline_asked, _task, _asked}, 50
    assert has_element?(view, "#simulation-outline-failed")

    typing(view, %{"rest" => %{"volume" => "3"}})
    assert_receive {:outline_asked, task, _asked}
    send(task, :make)
    settle(view)
    assert has_element?(view, "#simulation-outline-2", "Sent ×3")
    refute has_element?(view, "#simulation-outline-failed")
  end

  test "the first outline of a window says that it is being worked out" do
    html =
      render_component(&Window.outline/1,
        outline: nil,
        state: :building,
        form: %{recorded: [], rules: []},
        clients: []
      )

    assert html =~ ~s(id="simulation-outline-building")
    assert html =~ "Working out the list"
    refute html =~ "simulation-outline-table"
  end

  test "a window that cannot be copied says why", ctx do
    simulation = simulation(ctx, %{})
    view = open(ctx, simulation.id)
    now = DateTime.utc_now()

    type(view, %{
      "window" => %{
        "from" => FilterHelpers.format_datetime_local(now, "UTC"),
        "to" => FilterHelpers.format_datetime_local(DateTime.add(now, 3600, :second), "UTC")
      }
    })

    click(view, "#simulation-window-copy")
    assert has_element?(view, "#simulation-window-problems", "future")

    type(view, %{"window" => %{"from" => ""}})
    click(view, "#simulation-window-copy")
    assert has_element?(view, "#simulation-window-problems", "the window starts")
    assert %{recorded_from: nil} = stored(ctx, simulation)
  end

  test "a copy that goes is followed, and one that failed says so", ctx do
    simulation = simulation(ctx, %{})
    marked(ctx, simulation, %{"status" => "copying", "node" => to_string(node())})
    view = open(ctx, simulation.id)

    assert has_element?(view, "#simulation-window-copying")
    refute has_element?(view, "#simulation-window-copy")

    send(
      view.pid,
      {:simulation_recording, simulation.id, %{"status" => "copying", "copied" => 1500}}
    )

    assert has_element?(view, "#simulation-window-copying", "1,500 exchanges so far")

    failed =
      marked(ctx, stored(ctx, simulation), %{"status" => "failed", "error" => "The copy failed."})

    send(view.pid, {:simulation_recording, simulation.id, failed.recording})
    assert has_element?(view, "#simulation-window-failed", "The copy failed.")
    assert has_element?(view, "#simulation-window-copy")

    # Another's window does not move this page.
    send(view.pid, {:simulation_recording, Ecto.UUID.generate(), %{"status" => "ready"}})
    assert has_element?(view, "#simulation-window-failed")
  end

  test "Choose another window opens the two fields with the window it has", ctx do
    simulation =
      marked(ctx, simulation(ctx, %{}), %{"status" => "ready", "requests" => 0, "calls" => 0})

    view = open(ctx, simulation.id)
    refute has_element?(view, "#simulation-window-copy")

    click(view, "#simulation-window-choose")
    from = FilterHelpers.format_datetime_local(simulation.recorded_from, "UTC")
    assert has_element?(view, "#simulation-window-from[value='#{from}']")
    assert has_element?(view, "#simulation-window-help", "replaces")

    click(view, "#simulation-window-cancel")
    refute has_element?(view, "#simulation-window-copy")
    assert has_element?(view, "#simulation-outline-empty")
  end
end
