defmodule ReactiveProxy.Proxy.Streaming.LocalAnswer do
  @moduledoc """
  What a codec sends when a pipeline ended the exchange's steps
  (`Pipelines.Runner.stop/1`, or the cascade's `pipeline_result`): one
  place, so the H1 forwarder, the H2 holder codec and the H1→H2 bridge
  send the same bytes.

    * `:respond` — a step (Respond) or On error answered: the answer, its
      headers with its content type. A request-phase answer is served the
      way a mock is, with no upstream contact, and every applied
      pipeline's On response runs on it (`Streaming.MockResponseSteps`);
      a response-phase answer replaces the upstream's response as it
      stands.
    * `:error` — a failure no try and no On error answered: the exchange
      fails closed with `fail_closed/0`, 502 and a short JSON body that
      names nothing internal; no On response runs on it. The step id, the
      error type and the message go to the execution record only.

  When the response head has already gone to the client there is no
  answer to give: the codec closes the connection (HTTP/1.1) or resets the
  stream (HTTP/2) and records the error the same way.

  `put_recording/2` puts what the recorder writes on the pipeline meta:
  `answered_by: "pipeline"` for an answer (`http_exchanges.answered_by`),
  and the stop on every applied pipeline's execution
  (`Pipelines.StepOutcomes.record_stop/2`).
  """

  alias ReactiveProxy.Pipelines.StepOutcomes

  @fail_closed_status 502
  @fail_closed_body ~s({"error":"pipeline_failed"})

  @type answer :: %{
          required(:status) => 100..599,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary(),
          optional(:content_type) => String.t() | nil
        }

  @doc "The answer of an exchange that fails closed: 502, `{\"error\":\"pipeline_failed\"}`."
  @spec fail_closed() :: answer()
  def fail_closed do
    %{
      status: @fail_closed_status,
      headers: [{"content-type", "application/json"}],
      body: @fail_closed_body,
      content_type: "application/json"
    }
  end

  @doc """
  What to send for a stop: `{:respond, answer}` for an answer (On
  response runs on a request-phase one), `{:fail_closed, answer}` for an
  unanswered failure. nil for no stop.
  """
  @spec for_stop(map() | nil) :: {:respond | :fail_closed, answer()} | nil
  def for_stop(%{status: :respond, answer: %{} = answer}),
    do: {:respond, with_content_type(answer)}

  def for_stop(%{status: :error}), do: {:fail_closed, fail_closed()}
  def for_stop(_stop), do: nil

  @doc """
  The answer's headers with its content type: a `content-type` header
  added when the answer names one and its headers do not. Framing headers
  are the codec's.
  """
  @spec with_content_type(map()) :: answer()
  def with_content_type(%{} = answer) do
    headers = Map.get(answer, :headers) || []
    content_type = Map.get(answer, :content_type)

    has_type? =
      Enum.any?(headers, fn {name, _value} ->
        String.downcase(to_string(name)) == "content-type"
      end)

    headers =
      if content_type && not has_type?,
        do: headers ++ [{"content-type", content_type}],
        else: headers

    %{
      status: answer.status,
      headers: headers,
      body: Map.get(answer, :body) || <<>>,
      content_type: content_type
    }
  end

  @doc """
  The pipeline meta with what the recorder writes for a stop: the stop on
  the executions of the applied pipelines, and `answered_by: "pipeline"`
  for an answer. A nil meta stays nil.
  """
  @spec put_recording(map() | nil, map() | nil) :: map() | nil
  def put_recording(nil, _stop), do: nil
  def put_recording(pipeline_meta, nil), do: pipeline_meta

  def put_recording(pipeline_meta, stop) do
    pipeline_meta =
      pipeline_meta
      |> Map.update(:applied_pipelines, [], &StepOutcomes.record_stop(&1, stop))
      |> Map.update(:matching_pipelines, [], &StepOutcomes.record_stop(&1, stop))

    case stop do
      %{status: :respond} -> Map.put(pipeline_meta, :answered_by, "pipeline")
      _ -> pipeline_meta
    end
  end

  @doc "The request phase's stop the meta carries (`Runner.finish_cascade/2`), or nil."
  @spec request_stop(map() | nil) :: map() | nil
  def request_stop(%{result: %{status: status} = stop}) when status in [:respond, :error],
    do: stop

  def request_stop(_pipeline_meta), do: nil
end
