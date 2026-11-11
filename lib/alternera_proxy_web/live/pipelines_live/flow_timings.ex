defmodule AlterneraProxyWeb.PipelinesLive.FlowTimings do
  @moduledoc """
  The times the flow shows beside the steps' own in Configuration and
  Executions (`FlowComponents`): how long the exchange took to answer, on the
  Upstream step (unless the dry run reached no upstream: a step answered,
  or one refused the exchange) and the Response end; how long a Request step's calls took,
  as recorded on the exchange (its `summary.outbound_us`, every attempt and
  redirect, in whichever phase the step ran), with the step's own recorded
  time and each attempt in `steps`; the dry run's pipeline time, matching
  and every step summed,
  on the Response end; and, in the details, every time the exchange
  recorded. A dry run calls nothing, so the response and call times are
  the exchange's, as it ran.

  Beside them, what the ends show of the exchange: on the Request end its
  method, who made it (its proxy user, else the client's address) and when; on the
  Response end the status the client gets, the dry run's (what the
  pipeline as drawn would answer), else the one recorded.
  """

  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxyWeb.PipelinesLive.FlowState
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  @typedoc "What the exchange recorded of a step that called out."
  @type step_run :: %{
          outbound_us: non_neg_integer(),
          time_us: non_neg_integer(),
          reductions: non_neg_integer(),
          attempts: [
            %{
              attempt: pos_integer() | nil,
              status: integer() | nil,
              time_us: non_neg_integer()
            }
          ]
        }

  @type t :: %{
          response_us: non_neg_integer() | nil,
          upstream_us: non_neg_integer() | nil,
          pipeline_us: non_neg_integer() | nil,
          calls: %{String.t() => non_neg_integer()},
          steps: %{String.t() => step_run()},
          rows: [{String.t(), non_neg_integer(), String.t()}],
          status: pos_integer() | nil,
          way_out_error: String.t() | nil,
          recorded_answer?: boolean(),
          method: String.t() | nil,
          requested_at: DateTime.t() | nil,
          user: String.t() | nil,
          client_ip: String.t() | nil
        }

  @doc "The times to show, or nil outside Configuration and Executions."
  @spec build(FlowState.t()) :: t() | nil
  def build(%{details_tab: tab, preview: %{} = preview} = state)
      when tab in [:configuration, :executions] do
    # As recorded (`FlowState.recorded_view?/1`): what the exchange
    # recorded, a dry run's result left out.
    recorded? = FlowState.recorded_view?(state)
    preview = if recorded?, do: Map.put(preview, :dry, nil), else: preview
    exchange = exchange(preview)
    recorded_steps = FlowState.recorded_steps(state)
    steps = step_runs(recorded_steps)

    response_us = exchange && int(Map.get(exchange, :response_time_us))

    # As recorded has no dry run to say the upstream was not reached: the
    # request side's own answer says so (a Response cache hit).
    reached? =
      upstream_reached?(preview) and
        not (recorded? and FlowState.answered_on_request(recorded_steps) != nil)

    %{
      response_us: response_us,
      upstream_us: if(reached?, do: response_us),
      pipeline_us: if(recorded?, do: recorded_pipeline_us(state), else: pipeline_us(preview)),
      calls: Map.new(steps, fn {path, run} -> {path, run.outbound_us} end),
      steps: steps,
      rows: rows(exchange),
      status: status(preview, exchange),
      way_out_error: way_out_error(preview),
      recorded_answer?: recorded_answer?(preview),
      method: method(preview, exchange),
      requested_at: exchange && Map.get(exchange, :requested_at),
      user: exchange && user_name(Map.get(exchange, :proxy_user)),
      client_ip: exchange && Map.get(exchange, :client_ip)
    }
  end

  def build(_state), do: nil

  @doc "Microseconds in short: `840 µs`, `4.2 ms`, `866 ms`, `1.24 s`."
  @spec format(non_neg_integer()) :: String.t()
  def format(us) when us < 1000, do: "#{us} µs"
  def format(us) when us < 10_000, do: "#{Float.round(us / 1000, 1)} ms"
  def format(us) when us < 1_000_000, do: "#{round(us / 1000)} ms"
  def format(us), do: "#{Float.round(us / 1_000_000, 2)} s"

  # The status the client gets (`Preview.final/1`): after the pipelines
  # around this one ran their way out, which may answer otherwise (a
  # wrapper's inner parameter left unfilled fails its Continue), else after
  # this pipeline's own steps.
  defp status(%{dry: {:ok, result}}, exchange) do
    case Preview.final(result) do
      %{status: status} when is_integer(status) -> status
      _none -> status(nil, exchange)
    end
  end

  defp status(_preview, %{} = exchange), do: int(Map.get(exchange, :status_code))
  defp status(_preview, _none), do: nil

  # Why the way out ended in an error, when it did: the error's type and
  # message, and the step of which pipeline failed.
  defp way_out_error(%{dry: {:ok, result}}) do
    case Preview.final(result) do
      %{from: "way_out", error: %{} = error} ->
        where = [error.pipeline_name, error.step_id] |> Enum.reject(&is_nil/1)

        "#{error.type}: #{error.message}" <>
          if(where == [], do: "", else: " (#{Enum.join(where, " / ")})")

      _none ->
        nil
    end
  end

  defp way_out_error(_preview), do: nil

  # Whether the dry run went on to the upstream: not when a step answered
  # or the exchange stopped on an error before it (`PreviewUpstream`'s
  # states), as a refused Throttle step leaves it.
  defp upstream_reached?(%{dry: {:ok, %{upstream: %{state: state}}}}),
    do: state not in ["answered", "no_upstream", "not_called"]

  defp upstream_reached?(_preview), do: true

  # The status is the recording's though the pipeline makes its own answer:
  # a step's dry run would have written it (`Preview`'s `recorded_answer?`).
  defp recorded_answer?(%{dry: {:ok, %{upstream: %{recorded_answer?: true}}}}), do: true
  defp recorded_answer?(_preview), do: false

  # The method the client sent: the exchange's, else the dry run's
  # request as it came in.
  defp method(_preview, %{method: method}) when is_binary(method), do: method

  defp method(%{dry: {:ok, %{request: %{before: %{method: method}}}}}, _exchange)
       when is_binary(method),
       do: method

  defp method(_preview, _exchange), do: nil

  # A proxy user loaded with the exchange (`FlowState`), by the name the
  # monitor shows.
  defp user_name(%{display_name: name}) when is_binary(name) and name != "", do: name
  defp user_name(%{username: name}) when is_binary(name), do: name
  defp user_name(_none), do: nil

  defp exchange(%{exchange: %{} = exchange}), do: exchange
  defp exchange(_preview), do: nil

  # The dry run's: matching, and every step's time in every phase.
  defp pipeline_us(%{dry: {:ok, %{match: match} = result}}) do
    steps =
      result
      |> PreviewSetup.outcomes()
      |> Enum.map(&(int(Map.get(&1, :time_us)) || 0))
      |> Enum.sum()

    (int(Map.get(match, :us)) || 0) + steps
  end

  defp pipeline_us(_preview), do: nil

  # As recorded: the execution's own steps' time, every phase's
  # (`PipelineExecution`'s `step_time_us`); nil on a row from before it was kept.
  defp recorded_pipeline_us(%{preview: %{executions: executions}, pipeline: pipeline})
       when is_list(executions) do
    case Enum.find(executions, &(to_string(&1.pipeline_id) == to_string(pipeline.id))) do
      nil -> nil
      execution -> int(Map.get(execution, :step_time_us))
    end
  end

  defp recorded_pipeline_us(_state), do: nil

  # What the steps that made calls recorded, by path: a step seen again
  # (a loop's iterations) sums.
  defp step_runs(steps) do
    steps
    |> FlowState.with_inline_steps()
    |> Enum.reduce(%{}, fn step, runs ->
      case step_run(step) do
        %{outbound_us: 0} -> runs
        run -> Map.update(runs, to_string(get(step, :path)), run, &merge_runs(&1, run))
      end
    end)
  end

  # A step records each phase it ran in under that phase's key: a Request
  # that holds the body has nothing on its head entry.
  defp step_run(step) do
    phases =
      [step | Enum.map([:request_body, :response, :response_body], &get(step, &1))]
      |> Enum.filter(&is_map/1)

    summaries = Enum.map(phases, &(get(&1, :summary) || %{}))

    %{
      outbound_us: sum(summaries, :outbound_us),
      time_us: sum(phases, :time_us),
      reductions: sum(phases, :reductions),
      attempts: Enum.flat_map(summaries, &attempts/1)
    }
  end

  defp merge_runs(a, b) do
    %{
      outbound_us: a.outbound_us + b.outbound_us,
      time_us: a.time_us + b.time_us,
      reductions: a.reductions + b.reductions,
      attempts: a.attempts ++ b.attempts
    }
  end

  defp attempts(summary) do
    for call <- List.wrap(get(summary, :calls)), is_map(call), us = int(get(call, :time_us)) do
      %{attempt: int(get(call, :attempt)), status: int(get(call, :status)), time_us: us}
    end
  end

  defp sum(maps, key), do: maps |> Enum.map(&(int(get(&1, key)) || 0)) |> Enum.sum()

  # Every time the exchange recorded, in the order it ran.
  defp rows(nil), do: []

  defp rows(exchange) do
    pipeline_time = get(Map.get(exchange, :metadata) || %{}, :pipeline_time) || %{}

    [
      {"Request body received", Map.get(exchange, :request_body_received_us),
       "From the request's arrival to its body's last byte"},
      {"Pipelines: matching", get(pipeline_time, :match), "Every pipeline's match, summed"},
      {"Pipelines: request", get(pipeline_time, :request),
       "The pipelines' request phase, their calls included"},
      # When the proxy had the response head, not when it sent anything.
      {"Time to first byte", Map.get(exchange, :first_byte_response_time_us),
       "From the request's arrival to the response head the proxy got: the upstream's, a mock's or a step's answer"},
      {"Pipelines: response", get(pipeline_time, :response), "The pipelines' response phase"},
      {"Pipelines: waiting on calls", get(pipeline_time, :outbound),
       "Part of the phases above: the steps' calls outside the proxy"},
      {"Response time", Map.get(exchange, :response_time_us),
       "From the request's arrival to the response going back"}
    ]
    |> Enum.flat_map(fn {label, us, title} ->
      case {label, int(us)} do
        {_label, nil} -> []
        # No call waited on: nothing to say.
        {"Pipelines: waiting on calls", 0} -> []
        {_label, us} -> [{label, us, title}]
      end
    end)
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_value, _key), do: nil

  defp int(value) when is_integer(value) and value >= 0, do: value
  defp int(_value), do: nil
end
