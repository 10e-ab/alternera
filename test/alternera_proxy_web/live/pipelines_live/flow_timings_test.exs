defmodule AlterneraProxyWeb.PipelinesLive.FlowTimingsTest do
  @moduledoc """
  The times the flow shows beside the steps' own (`FlowTimings`): the
  exchange's response time, a Request step's recorded calls, the dry run's
  pipeline time and every time the exchange recorded.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive.FlowTimings

  defp state(preview, tab \\ :configuration),
    do: %{details_tab: tab, pipeline: %{id: "p1"}, preview: preview}

  test "a Request step's recorded calls, by its path" do
    execution = %{
      pipeline_id: "p1",
      summary: %{
        "steps" => [
          %{"path" => "before/0", "summary" => %{"outbound_us" => 41_000}},
          %{"path" => "before/1", "summary" => %{}}
        ]
      }
    }

    timings = FlowTimings.build(state(%{executions: [execution]}))
    assert timings.calls == %{"before/0" => 41_000}
    assert timings.response_us == nil
  end

  test "a Request step that ran in a body phase keeps its times under that phase" do
    execution = %{
      pipeline_id: "p1",
      summary: %{
        "steps" => [
          %{
            "path" => "implementation/0/try/0",
            "plugin" => "request",
            "outcome" => "skipped",
            "summary" => %{},
            "request_body" => %{
              "outcome" => "applied",
              "time_us" => 2334,
              "reductions" => 33_994,
              "summary" => %{
                "outbound_us" => 2083,
                "calls" => [%{"attempt" => 1, "status" => 200, "time_us" => 2083}]
              }
            }
          }
        ]
      }
    }

    timings = FlowTimings.build(state(%{executions: [execution]}))
    assert timings.calls == %{"implementation/0/try/0" => 2083}

    assert timings.steps["implementation/0/try/0"] == %{
             outbound_us: 2083,
             time_us: 2334,
             reductions: 33_994,
             attempts: [%{attempt: 1, status: 200, time_us: 2083}]
           }
  end

  test "the exchange's times, in the order they ran, and the dry run's pipeline time" do
    exchange = %{
      response_time_us: 866_000,
      first_byte_response_time_us: 865_000,
      request_body_received_us: nil,
      metadata: %{
        "pipeline_time" => %{"match" => 9, "request" => 0, "response" => 357, "outbound" => 0}
      }
    }

    dry = {:ok, %{match: %{us: 9}, request_outcomes: [], response: nil}}

    timings =
      FlowTimings.build(state(%{exchange: exchange, executions: [], dry: dry}, :configuration))

    assert timings.response_us == 866_000
    assert is_integer(timings.pipeline_us)

    assert Enum.map(timings.rows, &elem(&1, 0)) == [
             "Pipelines: matching",
             "Pipelines: request",
             "Time to first byte",
             "Pipelines: response",
             "Response time"
           ]
  end

  test "nothing in Tests" do
    assert FlowTimings.build(state(%{executions: []}, :tests)) == nil
  end

  test "formats" do
    assert FlowTimings.format(840) == "840 µs"
    assert FlowTimings.format(4_200) == "4.2 ms"
    assert FlowTimings.format(866_400) == "866 ms"
    assert FlowTimings.format(1_240_000) == "1.24 s"
  end
end
