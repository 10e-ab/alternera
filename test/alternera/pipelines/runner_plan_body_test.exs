defmodule Alternera.Pipelines.RunnerPlanBodyTest do
  @moduledoc """
  `Runner.plan_body/3`: whether a side's body phase can stream, decided on
  the walk the exchange takes, and the filters it then runs
  (`stream_start/1`, `stream_chunk/2`, `stream_finish/1`), which give the
  bytes the whole-body path gives for the same steps.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]

  alias Alternera.Pipelines.Runner
  alias Alternera.Pipelines.Runner.Error
  alias Alternera.Pipelines.WireSecrets

  # A filter: `prefix` before the body, each chunk upcased when `upcase`,
  # `suffix` after it. A body held whole goes through the same filter
  # (`Plugin.CallAdapter`).
  defmodule Filter do
    use Alternera.Plugin,
      id: "plan_filter",
      name: "Filter",
      description: "Streams.",
      streams: true

    @behaviour Alternera.Plugin.BodyFilter

    def init(settings), do: {:ok, settings}

    def stream_hold(%{hold: reason}), do: reason
    def stream_hold(_opts), do: nil

    def call(_inputs, %{skip: reason}, _context), do: {:skip, reason}

    def call(_inputs, opts, context) do
      if pid = Map.get(opts, :test), do: send(pid, {:init, context})

      writes =
        case Map.get(opts, :type) do
          nil -> []
          type -> [{%{in: headers(context.phase), name: "Content-Type"}, type}]
        end

      {:stream, Map.get(opts, :prefix, ""), {__MODULE__, opts}, writes}
    end

    defp headers(:request_body), do: :request_headers
    defp headers(:response_body), do: :response_headers

    @impl Alternera.Plugin.BodyFilter
    def chunk("boom" <> _, _opts), do: {:error, :script_error, "boom"}
    def chunk("torn" <> _, _opts), do: {:error, :malformed_body, "torn"}

    def chunk(chunk, opts) do
      if ms = Map.get(opts, :chunk_ms), do: Process.sleep(ms)
      _sum = Enum.reduce(1..Map.get(opts, :chunk_spin, 0)//1, 0, &+/2)
      {:ok, change(chunk, opts), opts}
    end

    @impl Alternera.Plugin.BodyFilter
    def finish(%{unfinished: true}), do: {:error, "Not A Slug", "cut short"}
    def finish(opts), do: {:ok, Map.get(opts, :suffix, ""), %{note: "done"}}

    defp change(bytes, %{upcase: true}), do: String.upcase(bytes)
    defp change(_bytes, %{drop: true}), do: ""
    defp change(bytes, _opts), do: bytes

    def editor, do: __MODULE__
    def describe(_settings), do: "filter"
  end

  # A body step not declared `streams: true`: it holds.
  defmodule Holder do
    use Alternera.Plugin, id: "plan_holder", name: "Holder", description: "Holds."
    def init(settings), do: {:ok, settings}
    def call(_inputs, _opts, _context), do: {:ok, []}
    def editor, do: __MODULE__
    def describe(_settings), do: "holder"
  end

  defp step(module, id, opts, extra \\ %{}) do
    Map.merge(
      %{
        plugin: module.__plugin__().id,
        id: id,
        path: "on_receive/#{id}",
        module: module,
        opts: opts,
        error: nil,
        needs: [:request_body, :response_body],
        streams?: Alternera.Plugin.streams(module, opts)
      },
      extra
    )
  end

  defp pipeline(id, sections),
    do: Map.merge(%{id: "00000000-0000-0000-0000-00000000000#{id}", name: "P#{id}"}, sections)

  defp flat(outcomes), do: List.flatten(outcomes)

  # Runs a plan over `chunks` and returns the bytes it sent.
  defp stream(filters, chunks) do
    {first, filters} = Runner.stream_start(filters)

    {middle, filters} =
      Enum.map_reduce(chunks, filters, fn chunk, filters ->
        Runner.stream_chunk(filters, chunk)
      end)

    {last, _summaries} = Runner.stream_finish(filters)
    IO.iodata_to_binary([first, middle, last])
  end

  describe "plan_body/3" do
    test "streams when every step on the walk streams, one filter per step in order" do
      pipelines = [
        pipeline(1, %{
          on_receive: [step(Filter, "a", %{prefix: "<"}), step(Filter, "b", %{suffix: ">"})]
        })
      ]

      assert {:stream, %{filters: filters, outcomes: outcomes}} =
               Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      assert length(filters) == 2
      assert Enum.map(flat(outcomes), & &1.outcome) == [:streamed, :streamed]
      assert stream(filters, ["ab", "c"]) == "<abc>"
    end

    test "what a response step writes around the body goes without the exchange's token" do
      stamped = WireSecrets.stamp("TOKEN", WireSecrets.new_token())
      settings = %{prefix: "<" <> stamped, suffix: stamped <> ">"}

      response = [
        pipeline(1, %{on_send: [step(Filter, "r", settings, %{path: "on_send/0"})]})
      ]

      assert {:stream, %{filters: filters}} =
               Runner.plan_body(response, :response_body, Runner.exchange(nil))

      # The body between passes as it came.
      assert stream(filters, ["-", stamped]) ==
               "<{{secret.TOKEN}}-" <> stamped <> "{{secret.TOKEN}}>"

      # A request step's pieces keep the stamp the upstream write resolves.
      request = [pipeline(1, %{on_receive: [step(Filter, "q", settings)]})]

      assert {:stream, %{filters: filters}} =
               Runner.plan_body(request, :request_body, Runner.exchange(nil))

      assert stream(filters, ["-"]) == "<" <> stamped <> "-" <> stamped <> ">"
    end

    test "one step that holds anywhere holds the side, naming it and why" do
      pipelines = [
        pipeline(1, %{on_receive: [step(Filter, "a", %{})]}),
        pipeline(2, %{on_receive: [step(Holder, "b", %{})]})
      ]

      assert {:hold, reason} = Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))
      assert reason =~ "plan_holder"
      assert reason =~ "not streamable"

      held = [pipeline(1, %{on_receive: [step(Filter, "a", %{hold: "needs it all"})]})]
      assert {:hold, reason} = Runner.plan_body(held, :request_body, Runner.exchange(nil))
      assert reason =~ "needs it all"
    end

    test "a step in a branch the walk does not take does not count" do
      choice = %{
        type: :choice,
        id: "pick",
        path: "on_receive/0",
        branches: [
          %{
            when: [%{"type" => "var", "name" => "go", "operator" => "equals", "value" => "yes"}],
            steps: [step(Holder, "h", %{})]
          }
        ],
        otherwise: [step(Filter, "f", %{prefix: "!"})]
      }

      exchange = %{Runner.exchange(nil) | vars: %{"go" => "no"}}

      assert {:stream, %{filters: [_]}} =
               Runner.plan_body([pipeline(1, %{on_receive: [choice]})], :request_body, exchange)

      assert {:hold, _} =
               Runner.plan_body(
                 [pipeline(1, %{on_receive: [choice]})],
                 :request_body,
                 %{exchange | vars: %{"go" => "yes"}}
               )
    end

    test "a disabled step is skipped as in the held path" do
      pipelines = [
        pipeline(1, %{
          on_receive: [step(Holder, "h", %{}, %{disabled: true}), step(Filter, "f", %{})]
        })
      ]

      assert {:stream, %{filters: [_]}} =
               Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))
    end

    test "the request side holds when a response step keeps the request body" do
      pipelines = [
        pipeline(1, %{
          on_receive: [step(Filter, "f", %{})],
          on_send: [step(Filter, "r", %{}, %{keeps_request_body?: true, path: "on_send/0"})]
        })
      ]

      assert {:hold, "a response step reads the request body"} =
               Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))
    end

    test "a step whose init skips is recorded skipped and the side still streams" do
      pipelines = [
        pipeline(1, %{
          on_receive: [
            step(Filter, "s", %{skip: "nothing to do"}),
            step(Filter, "f", %{suffix: "!"})
          ]
        })
      ]

      assert {:stream, %{filters: [_], outcomes: outcomes}} =
               Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      assert [%{outcome: :skipped, summary: %{reason: "nothing to do"}}, %{outcome: :streamed}] =
               flat(outcomes)
    end

    test "a content type a step sets reaches the plan and the next step's context" do
      pipelines = [
        pipeline(1, %{
          on_receive: [step(Filter, "a", %{type: "text/csv"}), step(Filter, "b", %{test: self()})]
        })
      ]

      assert {:stream, %{content_type: "text/csv"}} =
               Runner.plan_body(pipelines, :request_body, Runner.exchange(nil), "text/plain")

      assert_received {:init, %{content_type: "text/csv"}}

      unchanged = [pipeline(1, %{on_receive: [step(Filter, "a", %{})]})]

      assert {:stream, %{content_type: nil}} =
               Runner.plan_body(unchanged, :request_body, Runner.exchange(nil), "text/plain")
    end

    test "init gets the body step's context with the message's content type" do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "f", %{test: self()})]})]
      Runner.plan_body(pipelines, :request_body, Runner.exchange(nil), "text/plain")
      assert_received {:init, %{content_type: "text/plain"}}
    end
  end

  describe "the filters" do
    @cases [
      [%{prefix: "a"}, %{suffix: "z"}],
      [%{upcase: true}, %{prefix: "p"}],
      [%{prefix: "p"}, %{upcase: true}],
      [%{prefix: "p"}, %{drop: true, prefix: "r"}],
      [%{drop: true, suffix: "r"}, %{suffix: "s"}]
    ]

    test "give the bytes the whole-body path gives, however the body is cut" do
      for opts <- @cases, cut <- [["abc"], ["a", "bc"], ["", "a", "", "bc", ""]] do
        steps = opts |> Enum.with_index() |> Enum.map(fn {o, i} -> step(Filter, "s#{i}", o) end)
        pipelines = [pipeline(1, %{on_receive: steps})]

        whole = Runner.run_body(pipelines, :request_body, "abc").body

        {:stream, %{filters: filters}} =
          Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

        assert stream(filters, cut) == whole, "#{inspect(opts)} over #{inspect(cut)}"
      end
    end

    test "a filter that cannot go on fails its step, logged as a held step's failure" do
      # A pipeline that logs its failures as errors (the default is debug).
      pipelines = [
        pipeline(1, %{
          on_receive: [step(Filter, "a", %{}), step(Filter, "b", %{})],
          failure_log_level: "error"
        })
      ]

      {:stream, %{filters: [first_filter | _] = filters}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)
      assert {"ok", filters} = Runner.stream_chunk(filters, "ok")

      # The test env runs at `level: :none`; a module level lets the error
      # through without the global `Logger.configure/1` an async file can't use.
      raise_module_level(Runner, :error)

      log =
        capture_log(fn ->
          assert {:error, %{key: key, error: error}} = Runner.stream_chunk(filters, "boom!")
          send(self(), {:failure, key, error})
        end)

      assert_received {:failure, key, error}
      # The first filter fails: the second never sees the piece.
      assert key == first_filter.key

      assert %Error{
               type: "script_error",
               message: "boom",
               step_id: "a",
               pipeline_id: "00000000-0000-0000-0000-000000000001"
             } = error

      assert log =~ "[error]"
      assert log =~ ~s(Pipeline "P1")
      assert log =~ "failed in request_body"
      assert log =~ "script_error: boom"
    end

    test "a filter that cannot finish fails its step; a type that is no slug is failed" do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "a", %{unfinished: true})]})]

      {:stream, %{filters: filters}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)

      capture_log(fn ->
        assert {:error,
                %{
                  error: %Error{
                    type: "failed",
                    message: ~s("Not A Slug": cut short),
                    step_id: "a"
                  }
                }} =
                 Runner.stream_finish(filters)
      end)
    end
  end

  describe "stream_failed/2" do
    setup do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "a", %{}), step(Filter, "b", %{})]})]

      {:stream, %{filters: filters, outcomes: outcomes}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)
      %{filters: filters, outcomes: outcomes}
    end

    test "the failed step is failed with its error and type; the stop carries the error",
         %{filters: filters, outcomes: outcomes} do
      {:error, failure} = with_log(fn -> Runner.stream_chunk(filters, "boom") end) |> elem(0)

      assert {failed, stop} = Runner.stream_failed(outcomes, failure)

      assert [
               %{id: "a", outcome: :failed, error: "boom", error_type: "script_error"} = a,
               %{id: "b", outcome: :streamed} = b
             ] = flat(failed)

      refute Map.has_key?(a, :stream_key)
      refute Map.has_key?(b, :stream_key)

      assert %{
               status: :error,
               error: %Error{type: "script_error"},
               pipeline_id: "00000000-0000-0000-0000-000000000001",
               step_id: "a",
               handled_by: nil
             } = stop

      refute Runner.stream_body_failure?(failure)
    end

    test "bytes a step cannot read are the body's failure", %{filters: filters} do
      {:error, failure} = with_log(fn -> Runner.stream_chunk(filters, "torn") end) |> elem(0)

      assert %Error{type: "malformed_body", message: "torn"} = failure.error
      assert Runner.stream_body_failure?(failure)
    end

    test "finish reports each step's summary with the bytes it took and gave" do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "f", %{prefix: "<<"})]})]

      {:stream, %{filters: filters, outcomes: outcomes}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)
      {_out, filters} = Runner.stream_chunk(filters, "abc")
      {_last, summaries} = Runner.stream_finish(filters)

      assert [%{outcome: :streamed, summary: summary}] =
               outcomes |> Runner.stream_outcomes(summaries) |> flat()

      assert %{note: "done", bytes_in: 3, bytes_out: 5, time_us: time_us} = summary
      assert is_integer(time_us) and time_us >= 0
    end

    # The time in the step's plugin, summed over the pieces; the time the
    # body takes to arrive between them is not the step's.
    test "finish reports the time the step spent on the body" do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "f", %{chunk_ms: 5})]})]

      # Before the plan: the filter's start is part of the step's time.
      started = System.monotonic_time()

      {:stream, %{filters: filters, outcomes: outcomes}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)
      {_out, filters} = Runner.stream_chunk(filters, "ab")
      waiting = System.monotonic_time()
      Process.sleep(100)
      waited = System.monotonic_time() - waiting
      {_out, filters} = Runner.stream_chunk(filters, "cd")
      {_last, summaries} = Runner.stream_finish(filters)
      whole = System.monotonic_time() - started

      assert [%{summary: %{time_us: time_us}} = outcome] =
               outcomes |> Runner.stream_outcomes(summaries) |> flat()

      assert time_us >= 10_000
      # Against what the test measured, not a limit a busy machine passes:
      # with the wait counted, it would be in the sum twice.
      assert time_us <= System.convert_time_unit(whole - waited, :native, :microsecond)
      # The step's own time is its filter's, not the time it took to plan.
      assert outcome.time_us == time_us
    end

    # Its reductions alike, summed over the pieces, on the outcome rather
    # than in the plugin's summary.
    test "finish reports the reductions the step spent on the body" do
      pipelines = [pipeline(1, %{on_receive: [step(Filter, "f", %{chunk_spin: 20_000})]})]

      {:stream, %{filters: filters, outcomes: outcomes}} =
        Runner.plan_body(pipelines, :request_body, Runner.exchange(nil))

      {_first, filters} = Runner.stream_start(filters)
      {_out, filters} = Runner.stream_chunk(filters, "ab")
      {_out, filters} = Runner.stream_chunk(filters, "cd")
      {_last, summaries} = Runner.stream_finish(filters)

      assert [%{summary: summary} = outcome] =
               outcomes |> Runner.stream_outcomes(summaries) |> flat()

      # Two chunks of 20,000 additions over a range: some 10,000 reductions each.
      assert outcome.reductions >= 10_000
      refute Map.has_key?(summary, :reductions)
    end
  end
end
