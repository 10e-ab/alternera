defmodule ReactiveProxy.Proxy.Streaming.LocalAnswer do
  @moduledoc """
  What a codec sends when a pipeline ended the exchange's steps
  (`Pipelines.Runner.stop/1`, or the cascade's `pipeline_result`): one
  place, so the H1 forwarder, the H2 holder codec and the H1→H2 bridge
  send the same bytes.

    * `:respond` — a step (Respond) or On error answered: the answer, its
      headers with its content type. A request-phase answer (a step, a
      Implementation of own steps, On error) is served the way a mock is, with no
      upstream contact, and the response sides of the pipelines outside
      the one that answered run on it (`Streaming.MockResponseSteps`); a
      response-phase answer, which the outer response sides already
      shaped (`Pipelines.Runner.run_response/3`), replaces the upstream's
      response as it stands.
    * `:error` — a failure no try and no On error answered: the exchange
      fails closed with `fail_closed/1`, 502 and a short body that names
      nothing internal, `{"error":"pipeline_failed"}` or, for a client of
      XML, `<error>pipeline_failed</error>` (`fail_closed_type/2`, which
      the runner puts on the stop as `fail_closed_type`); no step runs on
      it. A `body_too_large` refusal keeps its own status, 413 for a
      request body. The step id, the error type and the message go to the
      execution record only.

  When the response head has already gone to the client there is no
  answer to give: the codec closes the connection (HTTP/1.1) or resets the
  stream (HTTP/2) and records the error the same way.

  `put_recording/2` puts what the recorder writes on the pipeline meta:
  `answered_by: "pipeline"` for an answer (`http_exchanges.answered_by`),
  `"cache"` for a response cache's hit,
  and the stop on every applied pipeline's execution
  (`Pipelines.StepOutcomes.record_stop/2`).
  """

  alias ReactiveProxy.MediaType
  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Pipelines.StepOutcomes
  alias ReactiveProxy.Proxy.ExchangeMetadata

  @fail_closed_status 502
  @fail_closed_body ~s({"error":"pipeline_failed"})
  @fail_closed_xml_body ~s(<?xml version="1.0" encoding="UTF-8"?><error>pipeline_failed</error>)

  @type answer :: %{
          required(:status) => 100..599,
          required(:headers) => [{String.t(), String.t()}],
          required(:body) => binary() | ReactiveProxy.Pipelines.Body.t(),
          optional(:trailers) => [{String.t(), String.t()}],
          optional(:content_type) => String.t() | nil
        }

  @doc """
  The answer of an exchange that fails closed: 502, with a body of the
  kind `content_type` names (`fail_closed_type/2`):
  `<?xml version="1.0" encoding="UTF-8"?><error>pipeline_failed</error>`
  for XML, `{"error":"pipeline_failed"}` for anything else (nil included).
  The content type is the kind's own (`answer_type/1`), never a vendor type
  the body does not follow.
  """
  @spec fail_closed(String.t() | nil) :: answer()
  def fail_closed(content_type) do
    content_type = answer_type(content_type)

    body =
      if MediaType.kind(content_type) == :xml,
        do: @fail_closed_xml_body,
        else: @fail_closed_body

    %{
      status: @fail_closed_status,
      headers: [{"Content-Type", content_type}],
      body: body,
      content_type: content_type
    }
  end

  @doc """
  The content type a fail-closed answer takes: the kind of the message
  that failed (`content_type`, JSON or XML) when the client takes it, else
  the first JSON or XML type the client's `Accept` names, else JSON.

  The client takes the message's kind when `Accept` is absent, has a range
  that matches the type (`*/*`, `application/*`, the type itself) or one of
  the same kind, or names neither JSON nor XML at all. So a browser, whose
  `Accept` ends in `*/*`, gets what the API it opened speaks, and a client
  that asks for XML alone gets XML from a JSON API. HTML document types
  (`application/xhtml+xml`) do not count as XML here: they say the client
  renders pages, not that it reads XML data.

  JSON is `application/json`; XML is `text/xml` when that is the type it
  came from and `application/xml` otherwise (`answer_type/1`). A vendor
  type (`application/vnd.x+json`) is not echoed: the body follows no
  vendor's schema.
  """
  @spec fail_closed_type(String.t() | nil, String.t() | nil) :: String.t()
  def fail_closed_type(accept, content_type) do
    ranges = accept |> MediaType.accepted() |> Enum.reject(&document_type?/1)
    essence = MediaType.essence(content_type)
    kind = MediaType.kind(content_type)
    asked = Enum.find(ranges, &(MediaType.kind(&1) != nil))

    cond do
      kind != nil and (asked == nil or Enum.any?(ranges, &takes?(&1, essence, kind))) ->
        answer_type(content_type)

      asked != nil ->
        answer_type(asked)

      true ->
        answer_type(nil)
    end
  end

  defp takes?(range, essence, kind),
    do: MediaType.matches?(range, essence) or MediaType.kind(range) == kind

  defp document_type?(range), do: range == "application/xhtml+xml"

  # The content type of a fail-closed answer of the kind `content_type`
  # names: `text/xml` kept, any other XML type `application/xml`, anything
  # else `application/json`.
  defp answer_type(content_type) do
    case {MediaType.kind(content_type), MediaType.essence(content_type)} do
      {:xml, "text/xml"} -> "text/xml"
      {:xml, _type} -> MediaType.base_type(:xml)
      _json_or_none -> MediaType.base_type(:json)
    end
  end

  @doc """
  What to send for a stop: `{:respond, answer}` for an answer (On
  response runs on a request-phase one), `{:fail_closed, answer}` for an
  unanswered failure. nil for no stop.
  """
  @spec for_stop(map() | nil) :: {:respond | :fail_closed, answer()} | nil
  def for_stop(%{status: :respond, answer: %{} = answer}),
    do: {:respond, with_content_type(answer)}

  # A body refused over a pipeline's limit keeps its 413 (request) or 502
  # (response): the status says what the client did wrong. Any other
  # failure's status stays in the execution record.
  def for_stop(%{status: :error, error: %{type: "body_too_large", status: status}} = stop)
      when status in [413, 502],
      do: {:fail_closed, %{fail_closed(Map.get(stop, :fail_closed_type)) | status: status}}

  def for_stop(%{status: :error} = stop),
    do: {:fail_closed, fail_closed(Map.get(stop, :fail_closed_type))}

  def for_stop(_stop), do: nil

  @doc """
  The answer's headers with its content type: a `Content-Type` header
  added when the answer names one and its headers do not (any case counts).
  The name is written as HTTP/1.1 sends the proxy's own headers; HTTP/2
  lowercases every name. Framing headers are the codec's.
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
        do: headers ++ [{"Content-Type", content_type}],
        else: headers

    %{
      status: answer.status,
      headers: headers,
      body: Map.get(answer, :body) || <<>>,
      trailers: Map.get(answer, :trailers) || [],
      content_type: content_type
    }
  end

  @doc """
  Releases a stop's answer body once the codec is done with it: a
  response cache's hit carries its body as a file linked for this hit
  (`Pipelines.Store.ResponseFill.pin/2`). A no-op for every other stop.
  """
  @spec release(map() | nil) :: :ok
  def release(%{answer: %{body: {:file, _path, _size} = body}}),
    do: Body.release(body)

  def release(_stop), do: :ok

  @doc """
  The exchange's metadata with what the recorder writes for a stop: the
  stop on the executions of the applied pipelines, and `answered_by:
  "pipeline"` for an answer.
  """
  @spec put_recording(ExchangeMetadata.t(), map() | nil) :: ExchangeMetadata.t()
  def put_recording(%ExchangeMetadata{} = meta, nil), do: meta

  def put_recording(%ExchangeMetadata{} = meta, stop) do
    meta = ExchangeMetadata.update_pipelines(meta, &StepOutcomes.record_stop(&1, stop))

    # A response cache's hit (spec 062 S3) says so: `answered_by: "cache"`.
    case stop do
      %{status: :respond} ->
        ExchangeMetadata.put(meta, :answered_by, Map.get(stop, :answered_by, "pipeline"))

      _ ->
        meta
    end
  end

  @doc "The request phase's stop the metadata carries (`Runner.finish_cascade/2`), or nil."
  @spec request_stop(ExchangeMetadata.t()) :: map() | nil
  def request_stop(%ExchangeMetadata{result: %{status: status} = stop})
      when status in [:respond, :error],
      do: stop

  def request_stop(%ExchangeMetadata{}), do: nil
end
