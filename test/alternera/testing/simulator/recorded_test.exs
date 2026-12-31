defmodule Alternera.Testing.Simulator.RecordedTest do
  @moduledoc """
  A simulation made of recorded traffic: the kept copy of a window, its
  flows, what a run sends of it and what answers from it.

  async: false: starts the forward listener, whose port is global, and the
  copy, the run, the proxy and the recorder are processes of the
  application, which reach the test's data in shared sandbox mode only.
  """
  use ExUnit.Case, async: false

  import Alternera.ReverseProxyTestHelpers
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.SimulatorFixtures
  import Alternera.TestHelpers

  alias Alternera.Proxy.HttpExchange
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulation.Rows
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Answers
  alias Alternera.Testing.Simulator.Kept
  alias Alternera.Testing.Simulator.Loader
  alias Alternera.Testing.Simulator.Outline
  alias Alternera.Testing.Simulator.Recording
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.TrafficRepo
  alias Alternera.UUIDv7TestHelper

  @moduletag timeout: 60_000

  setup do
    checkout_proxy_repos!()
    %{port: port} = start_forward_proxy!()
    upstream = start_upstream!()
    ctx = simulating(%{mask_headers: [], mask_query_params: [], mask_body_patterns: []})
    Map.merge(ctx, %{port: port, upstream: upstream, url: "http://127.0.0.1:#{upstream.port}"})
  end

  # Recorded traffic of the tenant, a request every 20 ms from a second ago.
  # Written as rows: the recorder writes through `TrafficRepo`, whose sandbox
  # transaction the copy's read (through `Repo`) does not see.
  defp record(ctx, paths, attrs \\ %{}) do
    from = DateTime.add(DateTime.utc_now(), -1, :second)

    for {path, index} <- Enum.with_index(paths) do
      at = DateTime.add(from, 10 + index * 20, :millisecond)

      HttpExchange
      |> Ash.Changeset.for_create(
        :create,
        Map.merge(
          %{
            tenant_id: ctx.tenant.id,
            method: "GET",
            url: ctx.url <> path,
            direction: :forward,
            status_code: 200,
            request_headers: %{"host" => "127.0.0.1:#{ctx.upstream.port}", "accept" => "*/*"},
            response_headers: %{"content-type" => "text/plain", "content-length" => "999"},
            response_text_body: "recorded " <> path,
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

    {from, DateTime.add(from, 10 + length(paths) * 20, :millisecond)}
  end

  # What the run's own exchanges answered, by path.
  defp answered(ctx, run, count) do
    exchanges(ctx, count)

    %{rows: rows} =
      TrafficRepo.query!(
        "SELECT url, status_code, response_text_body, response_headers FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND simulation_run_id = $2",
        [Ecto.UUID.dump!(ctx.tenant.id), Ecto.UUID.dump!(run.id)]
      )

    Map.new(rows, fn [url, status, body, headers] ->
      {URI.parse(url).path, {status, body, headers}}
    end)
  end

  defp copied(ctx, simulation, {from, to}) do
    :ok = Recording.subscribe(simulation.id)
    {:ok, simulation} = Recording.copy(simulation, from, to, ctx.developer)
    assert Recording.copying?(simulation)
    id = simulation.id
    assert_receive {:simulation_recording, ^id, %{"status" => "ready"} = recording}, 10_000
    {Ash.reload!(simulation, authorize?: false), recording}
  end

  defp kept(simulation, attrs) do
    Map.merge(
      %{
        id: Uniq.UUID.uuid7(),
        tenant_id: simulation.tenant_id,
        simulation_id: simulation.id,
        exchange_id: Ecto.UUID.generate(),
        client: false,
        by_pipeline: true,
        trace_id: Ecto.UUID.generate(),
        offset_us: 0,
        position: nil,
        ordinal: 1,
        direction: :forward,
        method: "GET",
        url: "http://erp.example/stock",
        host: "erp.example",
        path: "/stock",
        request_headers: %{},
        request_body: nil,
        request_problem: nil,
        redacted: [],
        status_code: 200,
        response_headers: %{},
        response_body: "kept",
        response_problem: nil,
        response_time_us: 1_000
      },
      attrs
    )
  end

  describe "the rows" do
    test "a row of recorded requests has a Volume and matches like a rule" do
      row = %{
        "id" => "a",
        "kind" => "recorded",
        "host_pattern" => "*.shop.example",
        "volume" => 3.5
      }

      assert Rows.check(:send_rows, [row]) == :ok
      assert Rows.per_second(row) == 0.0

      for {row, words} <- [
            {%{row | "volume" => -1}, "volume"},
            {%{row | "id" => "rest"}, "id"},
            {%{row | "host_pattern" => "not a host!"}, "host"},
            {Map.put(row, "conditions", [%{"type" => "request_body", "value" => "x"}]), "body"},
            {%{row | "kind" => "tape"}, "saved or recorded"}
          ] do
        assert {:error, message} = Rows.check(:send_rows, [row])
        assert message =~ words
      end
    end

    test "a rule may answer from the recording, slower or faster" do
      rule = %{"id" => "r", "answer" => "recorded", "time_factor" => 2.5}
      assert Rows.check(:answer_rules, [rule]) == :ok
      assert {:error, message} = Rows.check(:answer_rules, [%{rule | "time_factor" => 101}])
      assert message =~ "response time"
    end
  end

  describe "the kept copy" do
    test "holds the window's requests, and none of a simulation's run", ctx do
      window = record(ctx, ["/orders/1", "/orders/2", "/orders/3"])
      simulation = simulation(ctx, %{})
      {simulation, recording} = copied(ctx, simulation, window)

      assert %{"requests" => 3, "calls" => 0, "problems" => problems} = recording
      assert problems == %{}
      assert Recording.ready?(simulation)
      assert Recording.window_us(simulation) > 0

      requests = Kept.clients(simulation.id, nil, 10)
      assert Enum.map(requests, & &1.path) == ["/orders/1", "/orders/2", "/orders/3"]
      assert Enum.all?(requests, &(&1.method == "GET" and &1.direction == :forward))

      assert requests |> Enum.map(& &1.offset_us) |> Enum.sort() ==
               Enum.map(requests, & &1.offset_us)

      # The next page starts after the cursor.
      [first | _] = requests
      assert [_, _] = Kept.clients(simulation.id, {first.offset_us, first.id}, 10)

      answers = Kept.answers(simulation.id, Enum.map(requests, & &1.id))
      assert length(answers) == 3
      assert Enum.all?(answers, &(&1.client and &1.status_code == 200 and &1.root_id == &1.id))

      # An exchange a simulation's run made is never copied.
      record(ctx, ["/by-a-run"], %{simulation_run_id: Ecto.UUID.generate()})

      {_again, recording} =
        copied(ctx, simulation(ctx, %{}), {elem(window, 0), DateTime.utc_now()})

      assert recording["requests"] == 3
    end

    test "ties a call to its request by a correlation header, and reads its number", ctx do
      headers = %{"host" => "shop.example", "x-order" => "7"}
      {from, _to} = record(ctx, ["/orders"], %{request_headers: headers})
      Process.sleep(5)

      record(ctx, ["/stock"], %{
        url: "http://erp.example/stock",
        request_headers: Map.merge(headers, %{"host" => "erp.example", "X-Call" => " 2 "})
      })

      simulation = simulation(ctx, %{correlation_headers: ["X-Order"], sequence_header: "x-call"})
      {simulation, recording} = copied(ctx, simulation, {from, DateTime.utc_now()})

      assert %{"requests" => 1, "calls" => 1} = recording
      assert [request] = Kept.clients(simulation.id, nil, 10)
      assert request.path == "/orders"

      assert [call] =
               simulation.id |> Kept.answers([request.id]) |> Enum.reject(& &1.client)

      assert %{host: "erp.example", position: "2", root_id: root} = call
      assert root == request.id
    end

    test "sees a header sent twice, and a redacted header beside a query it cannot read",
         ctx do
      redacted = Alternera.DataRedactor.redacted_value()

      {from, _to} =
        record(ctx, ["/search?q=%zz"], %{
          request_headers: %{"host" => "shop.example", "authorization" => redacted}
        })

      record(ctx, ["/socket"], %{
        request_headers: %{"host" => "shop.example", "upgrade" => ["websocket", "h2c"]}
      })

      {simulation, recording} = copied(ctx, simulation(ctx, %{}), {from, DateTime.utc_now()})
      assert recording["problems"] == %{"redacted" => 1, "websocket" => 1}

      assert [%{redacted: ["header authorization"]}, %{request_problem: "websocket"}] =
               Kept.clients(simulation.id, nil, 10)
    end

    test "removing the window takes the recorded answers of everything else with it", ctx do
      window = record(ctx, ["/orders/1"])
      {simulation, _recording} = copied(ctx, simulation(ctx, %{}), window)
      assert simulation.rest_answer == "recorded"

      assert {:ok, simulation} = Recording.clear(simulation, ctx.developer)
      assert %{rest_answer: "mock", recorded_from: nil, recording: %{}} = simulation
      assert Kept.clients(simulation.id, nil, 10) == []
    end

    test "that passes the tenant's limit fails, keeps nothing and leaves the others", ctx do
      window = record(ctx, ["/a", "/b", "/c"])
      {first, recording} = copied(ctx, simulation(ctx, %{}), window)
      assert recording["bytes"] > 900
      assert Kept.tenant_bytes(ctx.tenant.id) == recording["bytes"]

      # The copy runs in a process of the application's.
      limits = Application.get_env(:alternera, :storage_limits)
      on_exit(fn -> Application.put_env(:alternera, :storage_limits, limits) end)

      Application.put_env(
        :alternera,
        :storage_limits,
        Keyword.put(limits, :simulation_copies_max_bytes, recording["bytes"] + 100)
      )

      second = simulation(ctx, %{})
      id = second.id
      :ok = Recording.subscribe(id)
      {from, to} = window
      {:ok, _} = Recording.copy(second, from, to, ctx.developer)
      assert_receive {:simulation_recording, ^id, %{"status" => "failed"} = failed}, 10_000
      assert failed["error"] =~ "does not fit"
      assert %{"requests" => 0, "calls" => 0} = Kept.counts(id)
      assert %{"requests" => 3} = Kept.counts(first.id)
    end

    test "goes when recordings of its age do", ctx do
      {simulation, _} = copied(ctx, simulation(ctx, %{}), record(ctx, ["/a"]))
      ended = simulation.recorded_to

      assert Recording.expire(ctx.tenant.id, ended) == 0
      assert %{"requests" => 1} = Kept.counts(simulation.id)

      assert Recording.expire(ctx.tenant.id, DateTime.add(ended, 1)) == 1
      assert %{"requests" => 0} = Kept.counts(simulation.id)
      simulation = Ash.reload!(simulation, authorize?: false)
      refute Recording.ready?(simulation)
      assert simulation.recording["error"] =~ "older than"
    end

    test "is refused for a window that has not ended, and while it is copied", ctx do
      simulation = simulation(ctx, %{})
      now = DateTime.utc_now()

      assert {:error, [message]} =
               Recording.copy(simulation, now, DateTime.add(now, 60, :second), ctx.developer)

      assert message =~ "future"

      assert {:error, [message]} =
               Recording.copy(simulation, now, DateTime.add(now, -1, :second), ctx.developer)

      assert message =~ "end after"

      switch_simulator(ctx.tenant, false)

      assert {:error, [message]} =
               Recording.copy(simulation, DateTime.add(now, -60, :second), now, ctx.developer)

      assert message =~ "turned off"
    end

    test "puts each flow together: the client's request, its calls and their places", ctx do
      simulation = simulation(ctx, %{})
      flow = Ecto.UUID.generate()
      late = Ecto.UUID.generate()

      rows = [
        kept(simulation, %{
          trace_id: flow,
          client: true,
          by_pipeline: false,
          path: "/orders",
          host: "shop.example"
        }),
        kept(simulation, %{trace_id: flow, offset_us: 10, response_body: "first"}),
        kept(simulation, %{trace_id: flow, offset_us: 20, response_body: "second", position: "2"}),
        kept(simulation, %{trace_id: flow, offset_us: 30, path: "/price", response_body: "price"}),
        # A flow whose request was made before the window.
        kept(simulation, %{trace_id: late, offset_us: 5})
      ]

      :ok = Kept.insert(rows)
      :ok = Kept.link(simulation.id)

      assert %{"requests" => 1, "calls" => 4} = Kept.counts(simulation.id)
      assert [request] = Kept.clients(simulation.id, nil, 10)
      assert request.path == "/orders"

      answers = Kept.answers(simulation.id, [request.id])
      assert length(answers) == 4

      by_body = Map.new(answers, &{&1.response_body, &1})
      assert by_body["first"].ordinal == 1
      assert by_body["second"].ordinal == 2
      assert by_body["price"].ordinal == 1
      assert Enum.all?(answers, &(&1.root_id == request.id))

      # What the rows and rules mean for the window, for the setup page.
      outline = Outline.build(%{simulation | rest_answer: "recorded", rest_volume: 2.0})
      assert %{partial?: false, approximate?: false, redacted: []} = outline

      assert [%{method: "GET", host: "shop.example", row: "rest", recorded: 1, to_send: 2} = sent] =
               outline.sent

      assert [%{host: "erp.example", count: 3, rule: "rest", answer: "recorded"}] = sent.calls

      Kept.delete(simulation.id)
      assert Kept.clients(simulation.id, nil, 10) == []
    end
  end

  describe "the recorded answers" do
    setup ctx do
      run_id = Ecto.UUID.generate()
      root = Ecto.UUID.generate()
      on_exit(fn -> Answers.drop(run_id) end)

      row = fn attrs ->
        Map.merge(
          %{
            root_id: root,
            client: false,
            by_pipeline: true,
            position: nil,
            ordinal: 1,
            method: "GET",
            host: "erp.example",
            path: "/stock",
            status_code: 200,
            response_headers: %{},
            response_body: "",
            response_problem: nil,
            response_time_us: 2_000
          },
          attrs
        )
      end

      Map.merge(ctx, %{run_id: run_id, root: root, row: row})
    end

    defp request(path, headers \\ %{}),
      do: %{method: "GET", host: "erp.example", path: path, headers: headers}

    test "a call is answered by its number, else by its place", ctx do
      %{run_id: run_id, root: root, row: row} = ctx
      until = System.monotonic_time(:millisecond) + 60_000

      entries =
        Answers.entries(
          run_id,
          [
            row.(%{client: true, response_body: "to the client"}),
            row.(%{response_body: "first"}),
            row.(%{ordinal: 2, response_body: "second", position: "7"})
          ],
          until
        )

      :ok = Answers.put(entries)
      find = &Answers.find(run_id, root, "trace", &1, &2, "x-call")

      assert {:ok, %{body: "to the client"}} = find.(true, request("/orders"))
      # By its number, wherever it comes.
      assert {:ok, %{body: "second"}} = find.(false, request("/stock", %{"x-call" => "7"}))
      # By its place: the first, the second, then none.
      assert {:ok, %{body: "first", maybe_mismatched: false}} = find.(false, request("/stock"))
      assert {:ok, %{body: "second"}} = find.(false, request("/stock"))
      assert find.(false, request("/stock")) == :miss
      assert find.(false, request("/unknown")) == :miss
      # Another sent request of the same recorded one counts its own calls.
      assert {:ok, %{body: "first"}} =
               Answers.find(run_id, root, "other", false, request("/stock"), nil)

      # A request the run did not send from the window has no recording.
      assert Answers.find(run_id, nil, "trace", false, request("/stock"), nil) == :miss
    end

    test "calls another system made to one address may have come in either order", ctx do
      %{run_id: run_id, root: root, row: row} = ctx

      entries =
        Answers.entries(
          run_id,
          [row.(%{by_pipeline: false}), row.(%{by_pipeline: false, ordinal: 2})],
          System.monotonic_time(:millisecond) + 60_000
        )

      :ok = Answers.put(entries)

      assert {:ok, %{maybe_mismatched: true}} =
               Answers.find(run_id, root, "trace", false, request("/stock"), nil)
    end

    test "are dropped when their time is out, and with the run", ctx do
      %{run_id: run_id, root: root, row: row} = ctx
      now = System.monotonic_time(:millisecond)
      :ok = Answers.put(Answers.entries(run_id, [row.(%{client: true})], now - 1))
      :ok = Answers.put(Answers.entries(run_id, [row.(%{})], now + 60_000))
      assert Answers.held(run_id) == 2

      Answers.sweep(run_id, now)
      assert Answers.held(run_id) == 1
      assert Answers.find(run_id, root, "t", true, request("/"), nil) == :miss

      Answers.drop(run_id)
      assert Answers.held(run_id) == 0
    end

    test "another node keeps them as long, by its own clock", ctx do
      %{run_id: run_id, row: row} = ctx
      here = System.monotonic_time(:millisecond)
      # The sender's clock is an hour behind this node's.
      there = here - 3_600_000
      entries = Answers.entries(run_id, [row.(%{})], there + 60_000)

      :ok = Answers.put_from(entries, there)
      Answers.sweep(run_id, System.monotonic_time(:millisecond) + 30_000)
      assert Answers.held(run_id) == 1

      Answers.sweep(run_id, System.monotonic_time(:millisecond) + 61_000)
      assert Answers.held(run_id) == 0
    end
  end

  defp play(ctx, simulation, attrs) do
    {:ok, simulation} =
      Simulation.update(simulation, attrs, actor: ctx.developer, tenant: ctx.tenant.id)

    {:ok, run} = Simulator.start(simulation, ctx.developer)
    on_exit(fn -> Simulator.stop(run, "the test") end)
    :ok = Simulator.subscribe(run.id)
    {run, await_end(run)}
  end

  describe "a run of a recorded window" do
    setup ctx do
      window = record(ctx, ["/orders/1", "/orders/2", "/stock"])
      {simulation, _recording} = copied(ctx, simulation(ctx, %{}), window)
      Map.put(ctx, :simulation, simulation)
    end

    test "is not started with recorded answers and nothing of the window to send", ctx do
      {:ok, simulation} =
        Simulation.update(ctx.simulation, %{rest_volume: 0.0},
          actor: ctx.developer,
          tenant: ctx.tenant.id
        )

      assert {:error, messages} = Simulator.start(simulation, ctx.developer)
      assert Enum.any?(messages, &(&1 =~ "Recorded answers need requests of the recorded window"))

      # Without a window, a rule that answers from the recording has nothing to answer from.
      rule = %{"id" => "r1", "host_pattern" => nil, "conditions" => %{}, "answer" => "recorded"}

      assert {:error, messages} =
               ctx
               |> simulation(%{answer_rules: [rule]})
               |> Simulator.start(ctx.developer)

      assert Enum.any?(messages, &(&1 =~ "Recorded answers need a recorded window"))
    end

    test "sends the window's requests, answered from the recording", ctx do
      {run, result} = play(ctx, ctx.simulation, %{rest_answer: "recorded", rest_time_factor: 0})

      assert result.status == :finished
      assert %{"sent" => 3, "failed" => 0, "not_sent" => 0, "left_out" => 0} = result.totals
      assert [%{"id" => "rest", "planned" => 3, "sent" => 3}] = result.totals["rows"]
      assert upstream_request_count(ctx.upstream) == 0

      assert [%{"answered_by" => "rest", "calls" => 3, "recorded" => 3, "missed" => 0}] =
               result.totals["answers"]

      answers = answered(ctx, run, 3)
      assert Map.keys(answers) == ["/orders/1", "/orders/2", "/stock"]

      for {path, {status, body, headers}} <- answers do
        assert status == 200
        assert body == "recorded " <> path
        assert headers["content-type"] == "text/plain"
        # Framed anew: the recorded length was the origin's.
        refute headers["content-length"] == "999"
      end

      assert run.setup["window"]["requests"] == 3
    end

    test "a row's Volume multiplies its requests, the rest's leaves the others out", ctx do
      orders = %{
        "id" => "orders",
        "kind" => "recorded",
        "host_pattern" => "127.0.0.1",
        "conditions" => [%{"type" => "path", "operator" => "starts_with", "value" => "/orders"}],
        "volume" => 2.5
      }

      {_run, result} =
        play(ctx, ctx.simulation, %{
          send_rows: [orders],
          rest_volume: 0,
          rest_answer: "recorded",
          rest_time_factor: 0
        })

      # Two requests at 2.5: two each, and the half adds up to one more.
      assert %{"sent" => 5, "failed" => 0} = result.totals
      assert [%{"id" => "orders", "planned" => 5, "sent" => 5}] = result.totals["rows"]
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "is played faster and more than once", ctx do
      {run, result} =
        play(ctx, ctx.simulation, %{
          playback_speed: 4,
          repeat: 2,
          rest_answer: "recorded",
          rest_time_factor: 0
        })

      assert %{"sent" => 6, "failed" => 0} = result.totals
      assert run.setup["window"]["repeat"] == 2
    end

    test "a request with no recorded answer fails, and the run counts it", ctx do
      # A saved request beside the window stands for no recorded request.
      saved = saved_request(ctx, ctx.url <> "/never-recorded")

      {_run, result} =
        play(ctx, ctx.simulation, %{
          send_rows: [send_row(saved, %{"rate" => 2})],
          rest_volume: 0.34,
          rest_answer: "recorded",
          rest_time_factor: 0,
          stop_at_failed_percent: 100
        })

      row = Enum.find(result.totals["rows"], &(&1["id"] == "s-#{saved.id}"))
      assert row["sent"] > 0 and row["failed"] == row["sent"]
      assert [answer] = result.totals["answers"]
      assert answer["missed"] == row["sent"]
      assert answer["refused"]["simulation_no_recording"] == row["sent"]
      assert upstream_request_count(ctx.upstream) == 0
    end

    test "the real system answers where a rule lets the window's requests through", ctx do
      allow_host(ctx, "127.0.0.1")
      real = rule("real", "real", %{"host_pattern" => "127.0.0.1"})
      {_run, result} = play(ctx, ctx.simulation, %{answer_rules: [real]})

      assert %{"sent" => 3, "failed" => 0} = result.totals
      assert upstream_request_count(ctx.upstream) == 3
    end
  end

  describe "requests that depend on each other" do
    # An order is created and then read. The run's system gives every order
    # the number 777; the recorded one was 100.
    defp order_window(ctx) do
      from = DateTime.add(DateTime.utc_now(), -1, :second)

      for {method, path, index} <- [{"POST", "/orders", 0}, {"GET", "/orders/100", 1}] do
        at = DateTime.add(from, 10 + index * 20, :millisecond)

        HttpExchange
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          method: method,
          url: ctx.url <> path,
          direction: :forward,
          status_code: 200,
          request_headers: %{"host" => "127.0.0.1:#{ctx.upstream.port}"},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"id":100}),
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          requested_at: at,
          responded_at: at
        })
        |> Ash.Changeset.force_change_attribute(:id, UUIDv7TestHelper.uuid7_from_datetime(at))
        |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
      end

      {from, DateTime.add(from, 60, :millisecond)}
    end

    defp script(id, source, target) do
      %{
        "id" => id,
        "plugin" => "script",
        "settings" => %{"language" => "lua", "source" => source, "target" => target}
      }
    end

    # Before: a read asks for the order the run made. After: a create
    # remembers the new number under the recorded one.
    defp order_pipeline(ctx, remember) do
      recall = """
      if req.method ~= "GET" then return "" end
      return tostring(recall("order", string.match(req.path, "(%d+)$")))
      """

      AlterneraWeb.ReplaySimulatorHost.private_pipeline(
        ctx.tenant,
        [script("recall", recall, %{"in" => "request_headers", "name" => "x-order"})],
        %{
          host_pattern: "127.0.0.1",
          after: [script("remember", remember, %{"in" => "vars", "name" => "remembered"})]
        }
      )
    end

    defp linked(ctx, upstream, remember, attrs \\ %{}) do
      ctx = Map.merge(ctx, %{upstream: upstream, url: "http://127.0.0.1:#{upstream.port}"})
      allow_host(ctx, "127.0.0.1")
      {simulation, _recording} = copied(ctx, simulation(ctx, %{}), order_window(ctx))
      real = rule("real", "real", %{"host_pattern" => "127.0.0.1", "allow_writes" => true})

      {_run, result} =
        play(
          ctx,
          simulation,
          Map.merge(
            %{answer_rules: [real], rest_pipeline_id: order_pipeline(ctx, remember).id},
            attrs
          )
        )

      {result, upstream_requests(upstream)}
    end

    @remember """
    if req.method == "POST" then remember("order", recorded.res.json.id, res.json.id) end
    return ""
    """

    test "a read asks for the order the run created, not the recorded one", ctx do
      upstream =
        start_upstream!(
          body: ~s({"id":777}),
          response_headers: [{"content-type", "application/json"}],
          delay_ms: 150
        )

      {result, requests} = linked(ctx, upstream, @remember)

      assert %{"sent" => 2, "failed" => 0, "skipped" => 0} = result.totals
      assert [create, read] = requests
      assert create =~ "POST /orders"
      # The read waited for the create's answer, which came after it was due.
      assert read =~ "GET /orders/100"
      assert read =~ ~r/x-order: 777/i
    end

    test "what After recalls is counted too, and nothing of it is kept", ctx do
      upstream =
        start_upstream!(
          body: ~s({"id":777}),
          response_headers: [{"content-type", "application/json"}]
        )

      # The read recalls the order before it is sent, and again on its answer.
      recall = """
      if req.method == "GET" then recall("order", recorded.res.json.id) end
      """

      {result, _requests} = linked(ctx, upstream, recall <> @remember)

      assert %{"sent" => 2, "failed" => 0, "after_failed" => 0} = result.totals
      assert [%{"name" => "order", "remembered" => 1, "recalled" => 2}] = result.totals["links"]
    end

    test "every copy of the read follows its own copy of the create", ctx do
      upstream =
        start_upstream!(
          body: ~s({"id":777}),
          response_headers: [{"content-type", "application/json"}]
        )

      {result, requests} = linked(ctx, upstream, @remember, %{rest_volume: 3.0})

      assert %{"sent" => 6, "failed" => 0, "skipped" => 0} = result.totals
      reads = Enum.filter(requests, &(&1 =~ "GET /orders/100"))
      assert length(reads) == 3
      assert Enum.all?(reads, &(&1 =~ ~r/x-order: 777/i))
    end

    test "a read whose create failed is skipped, and counted as skipped", ctx do
      upstream = start_upstream!(status: 500, body: "no")

      # The failed answer has no number: the create says so.
      remember = """
      if req.method == "POST" then remember("order", recorded.res.json.id, nil) end
      return ""
      """

      {result, requests} = linked(ctx, upstream, remember)

      assert %{"sent" => 1, "failed" => 1, "skipped" => 1, "not_sent" => 0} = result.totals
      assert [create] = requests
      assert create =~ "POST /orders"
    end

    test "a create that gets no answer skips its reads, though it remembered nothing", ctx do
      upstream = start_upstream!(body: ~s({"id":777}))
      # A port nothing listens on.
      {:ok, socket} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)

      {result, _requests} = linked(ctx, %{upstream | port: port}, @remember)

      assert %{"failed" => 1, "skipped" => 1} = result.totals
    end

    test "an After that fails is a problem of the row, and skips the reads", ctx do
      # No JSON in the answer: `res.json.id` fails the script.
      upstream = start_upstream!(status: 500, body: "no")

      {result, requests} = linked(ctx, upstream, @remember)

      assert %{"sent" => 1, "failed" => 1, "skipped" => 1} = result.totals
      assert [_create] = requests

      # The 500 is the request's failure; what After said of it stands apart.
      assert result.totals["after_failed"] == 1
      problems = result.totals["rows"] |> Enum.flat_map(&Map.keys(&1["after_problems"] || %{}))
      assert Enum.any?(problems, &(&1 =~ "On the answer: "))
    end

    test "reads of orders nobody makes do not wait for each other", ctx do
      upstream = start_upstream!(body: "ok", delay_ms: 400)
      started = System.monotonic_time(:millisecond)

      # Both requests have an After, and neither makes what the read recalls.
      {result, requests} = linked(ctx, upstream, ~s(return ""), %{rest_volume: 4.0})

      assert %{"sent" => 8, "skipped" => 0} = result.totals
      assert length(requests) == 8
      late = result.totals["rows"] |> Enum.map(&(&1["late_p95_ms"] || 0)) |> Enum.max()
      assert late < 300, "the requests waited for each other: #{late} ms late"
      assert System.monotonic_time(:millisecond) - started < 10_000
    end

    test "a read of what nobody made in the window goes out as recorded", ctx do
      upstream = start_upstream!(body: "ok")

      {result, requests} = linked(ctx, upstream, ~s(return ""))

      assert %{"sent" => 2, "skipped" => 0} = result.totals
      assert Enum.any?(requests, &(&1 =~ ~r/x-order: 100/i))
    end
  end

  describe "a call a sent request led to" do
    test "gets the recorded answer of the call in its place, then none", ctx do
      simulation = simulation(ctx, %{})
      flow = Ecto.UUID.generate()

      # The request is due at the window's end: the test makes its calls itself.
      request =
        kept(simulation, %{
          trace_id: flow,
          client: true,
          by_pipeline: false,
          offset_us: 59_000_000,
          url: "http://shop.example/orders",
          host: "shop.example",
          path: "/orders"
        })

      call =
        kept(simulation, %{trace_id: flow, offset_us: 59_000_010, response_body: "kept stock"})

      :ok = Kept.insert([request, call])
      :ok = Kept.link(simulation.id)
      now = DateTime.utc_now()

      {:ok, simulation} =
        Simulation.record_window(
          simulation,
          %{
            recorded_from: DateTime.add(now, -60, :second),
            recorded_to: now,
            recording: %{"status" => "ready", "requests" => 1, "calls" => 1}
          },
          actor: Alternera.SystemActor.new(),
          tenant: ctx.tenant.id
        )

      {:ok, simulation} =
        Simulation.update(simulation, %{rest_answer: "recorded", rest_time_factor: 0},
          actor: ctx.developer,
          tenant: ctx.tenant.id
        )

      {:ok, run} = Simulator.start(simulation, ctx.developer)
      on_exit(fn -> Simulator.stop(run, "the test") end)
      await(fn -> Answers.held(run.id) > 0 end)

      trace_id = Ecto.UUID.generate()

      :ok =
        Runs.expect(run.id, %{trace_id: trace_id, row: "rest", source: request.id, led_to?: true})

      trace = "00-#{String.replace(trace_id, "-", "")}-00f067aa0ba902b7-01"
      user = create_client(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      {name, login} =
        user.username
        |> Alternera.SecureIngressTestHelpers.basic_auth_header(
          user.__metadata__[:plaintext_password]
        )
        |> String.split(": ", parts: 2)
        |> List.to_tuple()

      stock = fn ->
        headers = [
          {"Host", "erp.example"},
          {name, login},
          {"Connection", "close"},
          {"traceparent", trace}
        ]

        {:ok, response} = h1_request(ctx.port, "GET", "http://erp.example/stock", headers)
        response
      end

      assert %{status: 200, body: "kept stock"} = stock.()
      # The recording has one call to it: a second has no answer.
      assert %{status: 502} = stock.()
      assert upstream_request_count(ctx.upstream) == 0
    end
  end

  defp await(done?, attempts \\ 100) do
    cond do
      done?.() -> :ok
      attempts == 0 -> flunk("it did not happen")
      true -> Process.sleep(20) && await(done?, attempts - 1)
    end
  end

  describe "a delivery of the loader" do
    setup do
      previous = Application.get_env(:alternera, :simulator)
      Application.put_env(:alternera, :simulator, lookahead_requests: 10)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:alternera, :simulator, previous),
          else: Application.delete_env(:alternera, :simulator)
      end)
    end

    defp deliveries(loader, taken \\ []) do
      Loader.more(loader)
      assert_receive {:loaded, ^loader, items, done?}, 5_000
      if done?, do: Enum.reverse(taken), else: deliveries(loader, [items | taken])
    end

    # A Volume of 10,000 made one of 1,000 requests ten million.
    test "counts the copies a Volume makes, and loses none", ctx do
      simulation = simulation(ctx, %{})

      requests =
        for n <- 1..4 do
          kept(simulation, %{client: true, by_pipeline: false, offset_us: n * 1_000})
        end

      :ok = Kept.insert(requests)

      plan = %{
        run_id: Ecto.UUID.generate(),
        simulation_id: simulation.id,
        recorded: %{
          rows: [],
          rest: %{id: Loader.rest(), volume: 25.0, compiled: nil},
          variables: %{},
          window_us: 1_000_000,
          speed: 1.0,
          repeat: 1
        }
      }

      {:ok, loader} =
        Loader.start_link(%{
          plan: plan,
          share: {0, 1},
          sender: self(),
          start_us: System.monotonic_time(:microsecond)
        })

      deliveries = deliveries(loader)
      assert Enum.all?(deliveries, &(length(&1) <= 10))

      items = List.flatten(deliveries)
      assert length(items) == 100
      assert items == Enum.sort_by(items, & &1.at)

      for {_source, copies} <- Enum.group_by(items, & &1.source, & &1.copy),
          do: assert(copies == for(n <- 0..24, do: "0.#{n}"))
    end
  end
end
