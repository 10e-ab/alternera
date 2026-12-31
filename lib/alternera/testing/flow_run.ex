defmodule Alternera.Testing.FlowRun do
  @moduledoc """
  Runs a request another system has handled through a pipeline, with the
  backends' recorded answers, and compares what the two did.

  The recorded flow (`Proxy.ExchangeFlow`) gives the request, the backend calls
  and the answer. The pipeline runs as a pipeline test does
  (`Pipelines.TestRun`): in-process, on a private store that starts empty, with
  no connection opened, no token fetched and nothing recorded. Its backend
  calls are answered from the recorded ones by what they are
  (`Testing.RecordedAnswers`). `Testing.FlowDiff` compares the two flows.

  The pipeline runs alone, as it is saved, whether it is enabled or not and
  whatever its host pattern says: the new integration usually has another host
  than the old one. Its conditions do apply, and a request they do not
  match is an error that names the condition.

  Nothing is run for a flow that is ambiguous or may still grow, or whose
  request body the recording did not keep whole.
  """

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.TestRun
  alias Alternera.Proxy.ExchangeFlow
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Settings
  alias Alternera.Testing.FlowDiff
  alias Alternera.Testing.IgnoreRuleMatcher
  alias Alternera.Testing.RecordedAnswers

  require Logger

  @type refusal ::
          :ambiguous
          | :incomplete
          | {:request_body, RecordedBody.reason()}
          | {:not_matched, map()}
          | {:failed, map()}
          | term()

  @typedoc """
  `new` is the flow the pipeline produced: `inbound` with a recorded
  exchange's answer fields, `calls` the ones it made
  (`t:RecordedAnswers.call/0`). `not_replayable` lists the steps no recorded
  call can answer; when there is one, the comparison says little.
  `unanswered` says why the pipeline had no answer to give back: it forwarded
  the request, and the recording has no answer to that call
  (`RecordedAnswers.unanswered/1`). Else it is nil.
  `failures` are the steps that failed in the run, called pipelines' included.
  """
  @type t :: %{
          old: ExchangeFlow.t(),
          new: FlowDiff.flow(),
          diff: FlowDiff.t(),
          unanswered: nil | :no_recorded_call | :not_delivered | {:body, RecordedBody.reason()},
          not_replayable: [map()],
          failures: [%{pipeline_id: term(), step_id: term(), type: term(), message: term()}],
          duration_us: non_neg_integer()
        }

  @doc """
  Runs the flow of `inbound`, a recorded exchange read whole, through
  `pipeline` (stored form). `pipelines` are the tenant's, for the ones it calls.
  Options: `:tenant` (its ignore rules), `:rules` in place of them, and
  `ExchangeFlow.fetch/2`'s.
  """
  @spec run(HttpExchange.t(), map(), [map()], keyword()) :: {:ok, t()} | {:error, refusal()}
  def run(%HttpExchange{} = inbound, pipeline, pipelines, opts \\ []) do
    with {:ok, flow} <- ExchangeFlow.fetch(inbound, opts),
         :ok <- comparable(flow),
         {:ok, body} <- request_body(flow.inbound) do
      run_flow(flow, body, pipeline, pipelines, opts)
    end
  end

  @doc """
  `pipelines` split into those whose conditions match `inbound`, so that
  `run/4` would run them, and the rest.
  """
  @spec split_matching(HttpExchange.t(), [pipeline]) :: {[pipeline], [pipeline]}
        when pipeline: map()
  def split_matching(%HttpExchange{} = inbound, pipelines) do
    # Conditions ask whether there is a body and never read it, so one that
    # was not kept whole counts as any other.
    body =
      case RecordedBody.read(inbound, :request) do
        {:ok, body} -> body
        {:error, _not_whole} -> "(not kept)"
      end

    input = input(inbound, body)
    Enum.split_with(pipelines, &TestRun.conditions_match?(&1, input, inbound.tenant_id))
  end

  defp comparable(%{ambiguous?: true}), do: {:error, :ambiguous}
  defp comparable(%{complete?: false}), do: {:error, :incomplete}
  defp comparable(_flow), do: :ok

  defp request_body(inbound) do
    with {:error, reason} <- RecordedBody.read(inbound, :request),
         do: {:error, {:request_body, reason}}
  end

  defp run_flow(flow, body, pipeline, pipelines, opts) do
    tenant_id = flow.inbound.tenant_id
    {:ok, answers} = RecordedAnswers.start_link(tenant_id: tenant_id, calls: flow.calls)

    try do
      result =
        TestRun.run(
          %{
            owner_id: pipeline.id,
            alone?: true,
            input: input(flow.inbound, body),
            upstream: RecordedAnswers.upstream(answers),
            call_answers: RecordedAnswers.answers(answers)
          },
          in_place(pipelines, pipeline),
          tenant_id: tenant_id
        )

      with {:ok, response} <- response(result) do
        # What the run made is kept as its exchanges would be: without what the
        # tenant and the run's Configuration steps redact.
        scope = DataRedactor.scope(tenant_id, result.directives)

        new = %{
          inbound: inbound(flow.inbound, response, scope),
          calls: RecordedAnswers.calls(answers, scope)
        }

        {:ok,
         %{
           old: flow,
           new: new,
           diff:
             FlowDiff.diff(flow, new,
               rules: rules(opts),
               correlation_header: Settings.get_correlation_header(tenant_id)
             ),
           unanswered: if(response == nil, do: RecordedAnswers.unanswered(answers)),
           not_replayable: RecordedAnswers.not_replayable(answers),
           failures: failures(result),
           duration_us: result.duration_us
         }}
      end
    after
      Agent.stop(answers)
    end
  end

  defp in_place(pipelines, pipeline) do
    id = to_string(pipeline.id)
    runs = Map.merge(pipeline, %{enabled: true, host_pattern: "*"})
    [runs | Enum.reject(pipelines, &(to_string(&1.id) == id))]
  end

  # The body is decoded (`RecordedBody`), so its coding and its length on the
  # wire no longer describe it.
  defp input(inbound, body) do
    head = OriginalRequest.head_of_exchange(inbound)

    headers =
      Map.reject(head.headers || %{}, fn {name, _value} ->
        HeaderUtils.lower_in?(to_string(name), ["content-encoding", "content-length"])
      end)

    headers =
      if body == "",
        do: headers,
        else: Map.put(headers, "content-length", Integer.to_string(byte_size(body)))

    %{method: head.method, url: head.url, headers: headers, body: body}
  end

  defp rules(opts) do
    Keyword.get_lazy(opts, :rules, fn ->
      IgnoreRuleMatcher.merge_ignore_rules(%{}, Keyword.get(opts, :tenant))
    end)
  end

  # What the client would have got, nil when the pipeline forwarded the
  # request and no recorded call answers it.
  defp response(%{outcome: :passed, observed: %{response: %{} = response}}), do: {:ok, response}

  defp response(%{outcome: :error, detail: %{reason: :no_stub_for_upstream}}), do: {:ok, nil}

  defp response(%{outcome: :stopped_matching, detail: detail}),
    do: {:error, {:not_matched, detail}}

  defp response(%{outcome: outcome, detail: detail}) do
    Logger.warning(
      "Flow run: the pipeline did not run to an answer: #{outcome} #{inspect(detail)}"
    )

    {:error, {:failed, detail}}
  end

  defp failures(%{observed: %{pipeline_steps: by_pipeline}}) do
    for {pipeline_id, outcomes} <- by_pipeline,
        outcome <- with_called(outcomes),
        Map.get(outcome, :outcome) == :failed do
      %{
        pipeline_id: Map.get(outcome, :pipeline_id) || pipeline_id,
        step_id: Map.get(outcome, :id),
        type: Map.get(outcome, :error_type),
        message: Map.get(outcome, :error)
      }
    end
  end

  defp failures(_nothing_observed), do: []

  defp with_called(outcomes),
    do: Enum.flat_map(outcomes, &[&1 | with_called(List.wrap(Map.get(&1, :calls)))])

  defp inbound(old, nil, _scope), do: %{method: old.method, url: old.url, status_code: nil}

  defp inbound(old, response, scope) do
    body = DataRedactor.redact_body(response.body || "", scope, :response)
    text? = String.valid?(body)

    %{
      method: old.method,
      url: old.url,
      status_code: response.status,
      response_headers: DataRedactor.redact_headers(response.headers, scope),
      response_body_decompressed: true,
      response_text_body: if(text?, do: body),
      response_binary_body: if(not text?, do: body)
    }
  end
end
