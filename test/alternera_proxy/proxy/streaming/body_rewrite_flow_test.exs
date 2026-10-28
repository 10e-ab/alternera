defmodule AlterneraProxy.Proxy.Streaming.BodyRewriteFlowTest do
  @moduledoc """
  Bodies under the flow (spec 056 S1, `contracts/the-flow.md` cases 13
  and 18):

    * a streamed response body runs through the response sides inner to
      outer: C's filter first, then A's (case 18), and the held path gives
      the same bytes;
    * a request body is held, not streamed, when the innermost applied
      pipeline has no pivot, since its steps make the response (case 13).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  defmodule Wrap do
    @moduledoc false
    use AlterneraProxy.Plugin,
      id: "flow_wrap",
      name: "Wrap",
      description: "Streams; wraps the body in its prefix and suffix.",
      feature: nil

    def init(settings), do: {:ok, settings}
    def requirements(_opts), do: [:request_body, :response_body]
    def streams?(_opts), do: true
    def stream_init(opts, _context), do: {:ok, opts.prefix, opts}
    def stream_chunk(chunk, opts), do: {:ok, chunk, opts}
    def stream_finish(opts), do: {:ok, opts.suffix, %{}}
    def request_body(body, opts, _context), do: {:ok, opts.prefix <> body <> opts.suffix, %{}}
    def response_body(body, opts, _context), do: {:ok, opts.prefix <> body <> opts.suffix, %{}}
    def editor, do: __MODULE__
    def describe(_settings), do: "wrap"
  end

  defp step(id, opts, side) do
    %{
      plugin: "flow_wrap",
      id: id,
      path: "flow/#{id}",
      module: Wrap,
      feature: nil,
      opts: opts,
      error: nil,
      skipped: [],
      contexts: %{},
      needs: if(side == :request, do: [:request_body], else: [:response_body]),
      streams?: true
    }
  end

  defp pipeline(id, flow) do
    %{
      id: id,
      name: id,
      flow: flow,
      on_error: %{request: [], response: []}
    }
  end

  defp continue_pivot, do: %{kind: :continue, id: "next", in_try: nil}

  defp stream(filters, chunks) do
    {first, filters} = Runner.stream_start(filters)

    {middle, filters} =
      Enum.map_reduce(chunks, filters, fn chunk, filters ->
        Runner.stream_chunk(filters, chunk)
      end)

    {last, _summaries} = Runner.stream_finish(filters)
    IO.iodata_to_binary([first, middle, last])
  end

  describe "case 18: the response filter chain" do
    test "C's filter applies first, then A's; the held path agrees" do
      a =
        pipeline("A", %{
          request: [],
          pivot: continue_pivot(),
          response: [step("wrap-a", %{prefix: "a(", suffix: ")"}, :response)]
        })

      c =
        pipeline("C", %{
          request: [],
          pivot: continue_pivot(),
          response: [step("wrap-c", %{prefix: "c(", suffix: ")"}, :response)]
        })

      exchange = Map.put(Runner.exchange(nil), :response, %{status: 200, headers: %{}})

      assert {:stream, plan} = Runner.plan_body([a, c], :response_body, exchange)
      assert Enum.map(plan.filters, & &1.step.step_id) == ["wrap-c", "wrap-a"]
      assert stream(plan.filters, ["x", "y"]) == "a(c(xy))"

      # Outcomes stay one list per pipeline, in the order given.
      assert [[%{id: "wrap-a"}], [%{id: "wrap-c"}]] = plan.outcomes

      held = Runner.run_body([a, c], :response_body, "xy", nil, exchange)
      assert held.body == "a(c(xy))"
    end

    test "request filters run outer to inner" do
      a =
        pipeline("A", %{
          request: [step("wrap-a", %{prefix: "a(", suffix: ")"}, :request)],
          pivot: continue_pivot(),
          response: []
        })

      c =
        pipeline("C", %{
          request: [step("wrap-c", %{prefix: "c(", suffix: ")"}, :request)],
          pivot: continue_pivot(),
          response: []
        })

      assert {:stream, plan} = Runner.plan_body([a, c], :request_body, Runner.exchange(nil))
      assert stream(plan.filters, ["x"]) == "c(a(x))"
    end
  end

  describe "case 13: a request body read by a pivotless flow" do
    test "is held, so the answer can be made from it" do
      c =
        pipeline("C", %{
          request: [step("wrap-c", %{prefix: "c(", suffix: ")"}, :request)],
          pivot: nil,
          response: []
        })

      assert {:hold, reason} = Runner.plan_body([c], :request_body, Runner.exchange(nil))
      assert reason =~ "makes the response"
    end

    test "an outer pipeline with a pivot and an inner one without: held" do
      a =
        pipeline("A", %{
          request: [step("wrap-a", %{prefix: "a(", suffix: ")"}, :request)],
          pivot: continue_pivot(),
          response: []
        })

      c = pipeline("C", %{request: [], pivot: nil, response: []})

      assert {:hold, _reason} = Runner.plan_body([a, c], :request_body, Runner.exchange(nil))
    end
  end
end
