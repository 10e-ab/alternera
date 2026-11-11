defmodule AlterneraProxy.Pipelines.BudgetTest do
  @moduledoc """
  A pipeline's deadline is a budget of step time: it starts at
  `deadline_ms`, each step's duration is subtracted, and a step that
  starts with none left fails with `deadline`. The wait between the
  request and the response phase is not charged. A step that runs past
  its own timeout fails with `timeout` and its result is discarded (an
  in-process step is not interrupted). A step's context carries
  `time_left_ms`, the lesser of its timeout and the budget left, and on an
  exchange that is a Request step's call, the time that call has left
  (`call_deadline`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  defmodule Sleeper do
    use AlterneraProxy.Plugin,
      id: "test-sleeper",
      name: "Sleeper",
      description: "Sleeps, then tags the message and reports its time left."

    alias AlterneraProxy.Plugin.Signature

    @impl true
    def init(settings), do: {:ok, settings}

    # It tags the head of the phase it runs in, either side's.
    @impl true
    def signature(_settings, derived),
      do: %{
        derived
        | writes:
            derived.writes ++
              [Signature.part_entry(:request_headers), Signature.part_entry(:response_headers)]
      }

    @impl true
    def call(_inputs, %{"ms" => ms, "tag" => tag}, context) do
      Process.sleep(ms)
      headers = if context.phase == :request, do: :request_headers, else: :response_headers
      {:ok, [{%{in: headers, name: tag}, "1"}], %{time_left_ms: context.time_left_ms}}
    end

    @impl true
    def editor, do: nil

    @impl true
    def describe(_settings), do: "sleeper"
  end

  @request %{method: "GET", host: "h", url: "http://h/", headers: %{}}

  defp sleeper(ms, tag, extra \\ %{}),
    do:
      Map.merge(
        %{
          plugin: "test-sleeper",
          module: Sleeper,
          opts: %{"ms" => ms, "tag" => tag},
          error: nil,
          id: tag,
          # Either side's head: its signature names no side.
          needs: [:request, :response]
        },
        extra
      )

  defp pipeline(on_receive, extra \\ %{}),
    do: Map.merge(%{id: "p", name: "p", tenant_id: "t", on_receive: on_receive}, extra)

  test "the budget starts at the deadline and each step's time is subtracted" do
    result =
      Runner.run_request(
        pipeline([sleeper(20, "a"), sleeper(0, "b")], %{deadline_ms: 1_000}),
        @request
      )

    assert result.status == :cont
    [first, second] = result.outcomes
    assert first.summary.time_left_ms == 1_000
    assert second.summary.time_left_ms <= 980
    assert %{"p" => left_us} = result.message.pipeline_state.budgets
    assert left_us <= 980_000
  end

  test "a step that starts with no budget left fails with deadline" do
    result =
      Runner.run_request(
        pipeline([sleeper(60, "a"), sleeper(0, "b")], %{deadline_ms: 50}),
        @request
      )

    assert result.status == :error
    assert result.error.type in ["deadline"]
    # The first step overran the budget: its result is discarded.
    refute Map.has_key?(result.message.headers, "a")
    refute Map.has_key?(result.message.headers, "b")
  end

  test "a step that overruns its own timeout fails with timeout and its result is discarded" do
    result = Runner.run_request(pipeline([sleeper(40, "a", %{timeout_ms: 10})]), @request)

    assert result.status == :error
    assert result.error.type == "timeout"
    refute Map.has_key?(result.message.headers, "a")
    assert [%{outcome: :failed, error_type: "timeout"}] = result.outcomes
  end

  test "a step's time left is the lesser of its timeout and the budget" do
    result =
      Runner.run_request(
        pipeline([sleeper(0, "a", %{timeout_ms: 300})], %{deadline_ms: 5_000}),
        @request
      )

    assert [%{summary: %{time_left_ms: 300}}] = result.outcomes

    result =
      Runner.run_request(
        pipeline([sleeper(0, "a", %{timeout_ms: 5_000})], %{deadline_ms: 200}),
        @request
      )

    assert [%{summary: %{time_left_ms: 200}}] = result.outcomes
  end

  test "the wait between the phases is not charged; the response phase spends what is left" do
    p =
      Map.put(pipeline([sleeper(20, "a")], %{deadline_ms: 300}), :on_send, [sleeper(20, "r")])

    request_result = Runner.run_request(p, @request)

    # The upstream takes longer than the whole deadline. The deadline leaves
    # the two 20 ms steps room on a loaded CI runner (100 ms flaked there).
    Process.sleep(350)

    result =
      Runner.run_response(
        [p],
        %{status: 200, headers: %{}},
        Runner.exchange(request_result.message)
      )

    assert result.status == :cont
    assert result.message.headers["r"] == "1"
  end

  test "a deadline error under continue is recorded and the walk goes on" do
    result =
      Runner.run_request(
        pipeline(
          [sleeper(60, "a", %{policy: :continue}), sleeper(0, "b", %{policy: :continue})],
          %{deadline_ms: 50}
        ),
        @request
      )

    assert result.status == :cont
    assert [%{error_type: "deadline"}, %{error_type: "deadline"}] = result.outcomes
  end

  describe "an exchange that is a Request step's call" do
    defp call_request(left_ms),
      do: Map.put(@request, :call_deadline, System.monotonic_time(:millisecond) + left_ms)

    test "a step's time left is no more than the call has left" do
      result =
        Runner.run_request(
          pipeline([sleeper(0, "a", %{timeout_ms: 5_000})], %{deadline_ms: 5_000}),
          call_request(300)
        )

      assert [%{summary: %{time_left_ms: left}}] = result.outcomes
      assert left in 1..300
    end

    test "a step that would run past the call fails with deadline, and the next does not start" do
      result =
        Runner.run_request(
          pipeline([sleeper(80, "a"), sleeper(0, "b")], %{deadline_ms: 5_000}),
          call_request(50)
        )

      assert result.status == :error
      assert result.error.type == "deadline"
      assert [%{id: "a", outcome: :failed, error_type: "deadline"}] = result.outcomes
      refute Map.has_key?(result.message.headers, "a")
    end

    test "a step that starts past the call's time fails with deadline, naming the call" do
      result =
        Runner.run_request(
          pipeline([sleeper(0, "a")], %{deadline_ms: 5_000}),
          call_request(-1)
        )

      assert result.status == :error
      assert %{type: "deadline", message: message} = result.error
      assert message =~ "Request step that made this call"
    end
  end
end
