defmodule AlterneraProxy.Plugin.HoldingCacheTest do
  @moduledoc """
  A holding step's two cache mechanisms (`Plugin.CallAdapter`)
  through the runner, with a cache written on the SDK alone
  (`MemoCacheTestPlugin`): an answer from `call/3` that lands below the
  step's Close, and a body observer from `leave/3` that the door feeds
  (`Store.ResponseFill`) or, for an answer made on the request side,
  `Runner.store_local_fills/2` feeds whole.
  """
  use ExUnit.Case, async: true

  import AlterneraProxy.LogLevelHelpers, only: [raise_module_level: 2]
  import ExUnit.CaptureLog

  alias AlterneraProxy.MemoCacheTestPlugin, as: Memo
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Pipelines.Store.ResponseFill
  alias AlterneraProxy.Plugin.CallAdapter

  @request %{
    id: "r1",
    method: "GET",
    host: "h",
    url: "http://h/rates",
    path: "/rates",
    headers: %{}
  }

  setup do
    table = :"memo_#{System.unique_integer([:positive])}"
    :ets.new(table, [:named_table, :public, :set])
    %{table: table}
  end

  defp step(id, plugin, settings), do: %{"id" => id, "plugin" => plugin, "settings" => settings}
  defp close(of), do: step("#{of}-close", "close", %{"of" => of})

  defp mark(id, header) do
    step(id, "set", %{
      "direction" => "response",
      "values" => [%{"to" => %{"in" => "response_headers", "name" => header}, "value" => "yes"}]
    })
  end

  # A Throttle step and its Close, prepared, with the memo cache in its place.
  defp pipeline(
         table,
         implementation \\ [step("up", "upstream", %{})],
         dry_run? \\ false,
         extra \\ %{}
       ) do
    sections = %{
      before: [step("memo", "throttle", %{"max_concurrent" => 1})],
      implementation: implementation,
      after: [mark("inside", "X-Inside"), close("memo"), mark("below", "X-Below")]
    }

    p =
      Map.merge(
        %{id: "p", name: "p", tenant_id: "t"},
        Runner.prepare(sections, %{tenant_id: "t", pipeline_id: "p", dry_run?: dry_run?})
      )

    settings =
      Map.merge(%{"key" => "${method} ${path}", "table" => Atom.to_string(table)}, extra)

    {:ok, opts} = Memo.init(settings)
    adapter = CallAdapter.extras(Memo, settings)

    steps =
      Enum.map(p.flow.request, fn
        %{id: "memo"} = s -> %{s | module: Memo, opts: opts, adapter: adapter}
        s -> s
      end)

    put_in(p.flow.request, steps)
  end

  defp request_side(p, request \\ @request) do
    request = Map.put_new(request, :pipeline_owner, self())
    result = Runner.run_request(p, request)
    {Runner.finish_cascade(result.message, [Runner.applied(p, result)]), result}
  end

  defp header(message, name) do
    Enum.find_value(message.headers, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end

  defp ran(result), do: result.outcomes |> List.flatten() |> Enum.map(& &1.id)
  defp outcome(result, id), do: result.outcomes |> List.flatten() |> Enum.find(&(&1.id == id))

  # The door: the head through After, then the upstream's body through
  # whatever it opened at the head.
  defp response_back(applied, request, body) do
    back =
      Runner.run_response(
        applied,
        %{status: 200, headers: %{"content-type" => "text/plain"}},
        Runner.exchange(request)
      )

    back.exchange
    |> Runner.response_fills()
    |> ResponseFill.open(%{status: 200, headers: [{"Content-Type", "text/plain"}]})
    |> then(fn fill -> Enum.reduce(body, fill, &ResponseFill.feed(&2, &1)) end)
    |> ResponseFill.finalize()

    back
  end

  test "a miss runs on and its Close observes the body; a hit answers below the Close", %{
    table: t
  } do
    p = pipeline(t)

    {{request, applied}, first} = request_side(p)
    assert %{outcome: :applied, summary: %{memo: "miss"}} = outcome(first, "memo")

    back = response_back(applied, request, ["one ", "two"])
    assert %{summary: %{memo: "keeping"}} = outcome(back, "memo-close")

    # Kept with the door's head (`open/2`), its header names in their own
    # case, not the Close's.
    assert [{"GET " <> _path, %{body: "one two", headers: [{"Content-Type", "text/plain"}]}}] =
             :ets.tab2list(t)

    {{hit, applied}, second} = request_side(p)

    assert %{outcome: :responded, summary: %{memo: "hit", skipped_to: "after/1"}} =
             outcome(second, "memo")

    assert %{status: :respond, own: true, below: "after/1", answer: answer} = hit.pipeline_result
    assert answer.body == "one two"
    assert {"x-memo", "hit"} in answer.headers

    served =
      Runner.run_response(
        applied,
        %{status: 200, headers: Map.new(answer.headers)},
        Runner.exchange(hit)
      )

    assert "below" in ran(served)
    refute "inside" in ran(served)
  end

  test "a body that does not end cleanly is not kept", %{table: t} do
    {{request, applied}, _first} = request_side(pipeline(t))
    back = Runner.run_response(applied, %{status: 200, headers: %{}}, Runner.exchange(request))

    back.exchange
    |> Runner.response_fills()
    |> ResponseFill.open(%{status: 200, headers: []})
    |> ResponseFill.feed("half")
    |> ResponseFill.discard("aborted")

    assert :ets.tab2list(t) == [aborts: 1]

    # The door's cleanup after it, on every way out, does not abort again.
    Runner.abandon_response_fills(back.exchange)
    assert :ets.tab2list(t) == [aborts: 1]
  end

  test "an exchange that ends before the door opens the body aborts the observer once", %{
    table: t
  } do
    {{request, applied}, _first} = request_side(pipeline(t))
    back = Runner.run_response(applied, %{status: 200, headers: %{}}, Runner.exchange(request))
    assert %{summary: %{memo: "keeping"}} = outcome(back, "memo-close")

    Runner.abandon_response_fills(back.exchange)
    Runner.abandon_response_fills(back.exchange)
    assert :ets.tab2list(t) == [aborts: 1]
  end

  defmodule Probe do
    @moduledoc false
    # A body observer that tells the test each call it gets.
    def open(_head, pid), do: tell(pid, :open)
    def chunk(bytes, pid), do: tell(pid, {:chunk, bytes})
    def finish(_trailers, pid), do: tell(pid, :finish)
    def abort(reason, pid), do: tell(pid, {:abort, reason})

    defp tell(pid, call) do
      send(pid, {:probe, call})
      {:ok, pid}
    end
  end

  test "an observer that ended is not opened or fed after it" do
    observing = %{observer: {Probe, self()}, once: :atomics.new(1, []), local?: false}

    # A later response step answered: the walk's cleanup aborted it.
    ResponseFill.abandon(observing, "abandoned")
    assert_received {:probe, {:abort, "abandoned"}}

    [observing]
    |> ResponseFill.open(%{status: 200, headers: []})
    |> ResponseFill.feed("late")
    |> ResponseFill.finalize()

    ResponseFill.observe_whole(Map.put(observing, :head, %{status: 200, headers: []}), "late")
    refute_received {:probe, _call}
  end

  test "a finished body is not aborted by the cleanup that follows", %{table: t} do
    {{request, applied}, _first} = request_side(pipeline(t))
    back = response_back(applied, request, ["all"])

    Runner.abandon_response_fills(back.exchange)
    assert [{"GET " <> _path, %{body: "all"}}] = :ets.tab2list(t)
  end

  test "the end is called once across processes", %{table: t} do
    {{request, applied}, _first} = request_side(pipeline(t))
    back = Runner.run_response(applied, %{status: 200, headers: %{}}, Runner.exchange(request))

    fill =
      back.exchange
      |> Runner.response_fills()
      |> ResponseFill.open(%{status: 200, headers: []})
      |> ResponseFill.feed("all")

    # A bridge finishes in a process of its own; the forwarder cleans up
    # in its own.
    Task.await(Task.async(fn -> ResponseFill.finalize(fill) end))
    Runner.abandon_response_fills(back.exchange)

    assert [{"GET " <> _path, %{body: "all"}}] = :ets.tab2list(t)
  end

  test "leave/3 reads the exchange at the Close through its inputs", %{table: t} do
    {{request, applied}, _first} = request_side(pipeline(t))

    back =
      Runner.run_response(
        applied,
        %{status: 200, headers: %{"cache-control" => "no-store"}},
        Runner.exchange(request)
      )

    assert %{summary: %{memo: "not kept", reason: "no-store"}} = outcome(back, "memo-close")
    assert Runner.response_fills(back.exchange) == []
  end

  test "an answer made on the request side is observed whole", %{table: t} do
    respond = [step("own", "respond", %{"status" => 200, "body" => "made here"})]
    {{request, applied}, _first} = request_side(pipeline(t, respond))
    assert %{status: :respond, answer: answer} = request.pipeline_result

    back =
      Runner.run_response(
        applied,
        %{status: 200, headers: Map.new(answer.headers)},
        Runner.exchange(request)
      )

    assert Runner.response_fills(back.exchange) == []
    Runner.store_local_fills(back.exchange, answer.body)

    # `open/2` gets the answer's head as it reached the Close: the After
    # step above the Close marked it.
    assert [{"GET " <> _path, %{body: "made here", headers: [{"X-Inside", "yes"}]}}] =
             :ets.tab2list(t)
  end

  test "a preview enters, reads an entry, and never writes one", %{table: t} do
    preview = pipeline(t, [step("up", "upstream", %{})], true)

    {{request, applied}, first} = request_side(preview)
    assert %{summary: %{memo: "miss", writes: false}} = outcome(first, "memo")
    back = response_back(applied, request, ["seen"])
    assert %{summary: %{memo: "not kept"}} = outcome(back, "memo-close")
    assert :ets.tab2list(t) == []

    :ets.insert(t, {"GET /", %{status: 200, headers: [], body: "kept"}})
    {{hit, _applied}, _second} = request_side(preview)
    assert %{status: :respond, answer: %{body: "kept"}} = hit.pipeline_result
  end

  test "leave/3 writes the response's headers at its Close, after the observer took the head",
       %{table: t} do
    p = pipeline(t, [step("up", "upstream", %{})], false, %{"mark" => "X-Memo-State"})
    {{request, applied}, _first} = request_side(p)
    back = response_back(applied, request, ["body"])

    assert header(back.message, "x-memo-state") == "keeping"

    # The door's head, which the entry keeps, never had it.
    assert [{_key, %{headers: [{"Content-Type", "text/plain"}]}}] =
             :ets.tab2list(t) |> Enum.reject(&match?({:aborts, _}, &1))
  end

  test "a write from leave/3 to anything but the response's headers is dropped, logged",
       %{table: t} do
    # config/test.exs silences the logger; the refusal's log is the contract.
    raise_module_level(AlterneraProxy.Plugin.CallAdapter, :error)
    p = pipeline(t, [step("up", "upstream", %{})], false, %{"mark_request" => "X-Late"})
    {{request, applied}, _first} = request_side(p)

    log =
      capture_log(fn ->
        back = response_back(applied, request, ["body"])
        assert %{summary: %{memo: "keeping"}} = outcome(back, "memo-close")
        assert header(back.message, "x-late") == nil
      end)

    assert log =~ "returned invalid writes from leave/3"
  end
end
