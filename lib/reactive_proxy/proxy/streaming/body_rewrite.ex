defmodule ReactiveProxy.Proxy.Streaming.BodyRewrite do
  @moduledoc """
  Rewrites a held request or response body by running the body phase of
  the applied pipelines' steps (`Pipelines.Runner.run_body/5`).

  The codec hands over the entity body: the bytes between the head and the
  end of the message with any chunked framing removed, still in its
  `Content-Encoding`. It is decoded, within the tenant's
  `body_inspect_max_bytes`, transformed, and encoded again with the same
  coding, so the receiver gets what it would have got from the sender, with
  the pipelines' change applied. The codec then frames it with a new
  `Content-Length`.

  A body is not rewritten (`{:skip, reason}`) when its coding is one the
  proxy cannot decode (an unknown coding, or several), when it decodes to
  more than the cap, when it is not a complete encoded stream, or when it
  cannot be encoded again. The codec then forwards the original bytes, and
  the pipeline execution records the reason (`record_outcome/3`).

  When the steps ran but would make the body larger than the cap, the
  original bytes are forwarded too (`{:unchanged, outcomes}`), and the
  steps' outcomes are kept: each step that changed the body is recorded as
  skipped with the reason, so the execution still shows which steps ran.
  """

  require Logger

  alias ReactiveProxy.Compression
  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.StepOutcomes

  @over_cap "rewritten body over the cap"

  @rewritable_codings ~w(identity gzip x-gzip deflate br zstd)

  # The first compression of a body happens on the request path, so brotli
  # is run at a CDN-style quality rather than the library's slow maximum
  # (the same reasoning as the mock serve-time re-compression).
  @brotli_quality 5

  @type side :: :request | :response

  @typedoc "Per pipeline given, the outcomes of its steps that took the body."
  @type step_outcomes :: [[Runner.outcome()]]

  @type outcome ::
          {:applied, step_outcomes()}
          | {:unchanged, step_outcomes()}
          | {:skipped, String.t()}

  @doc """
  The applied pipelines that have a step asking for this side's body, or,
  for the request, a step that reads the request body in a response phase
  (`Runner.keep_request_body?/1`). `[]` means the body need not be held
  for them.
  """
  @spec pipelines_for([map()], side()) :: [map()]
  def pipelines_for(pipelines, side) when is_list(pipelines) do
    phase = phase(side)

    Enum.filter(pipelines, fn pipeline ->
      Runner.needs_phase?([pipeline], phase) or
        (side == :request and Runner.keep_request_body?([pipeline]))
    end)
  end

  def pipelines_for(_pipelines, _side), do: []

  @doc """
  Rewrites `entity`, encoded with `content_encoding` (a header value, or
  nil), within `cap` decoded bytes, by running the body phase of the given
  pipelines' steps (`Pipelines.Runner.run_body/4`) on the decoded body.
  `content_type` is the message's `Content-Type` value (or nil), handed to
  the steps in their context; a step may set a new one.

  Returns `{:ok, new_entity, rewritten, outcomes, new_content_type}` with
  the encoded result, the decoded one (what the recording shows as the
  body after the pipelines), and the `Content-Type` value to send in place
  of the message's (`put_content_type/2`), or nil when the steps left it
  as it was. A step that set only the content type comes back here too,
  with the original entity. `{:unchanged, outcomes}` when the steps leave
  body and content type as they were or would make the body larger than
  the cap (forward the original bytes and head), or `{:skip, reason}` when
  the steps did not run.
  """
  @spec rewrite(binary(), String.t() | nil, pos_integer(), [map()], side(), String.t() | nil) ::
          {:ok, binary(), binary(), step_outcomes(), String.t() | nil}
          | {:unchanged, step_outcomes()}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, cap, pipelines, side, content_type \\ nil)
      when is_binary(entity) do
    case rewrite(
           entity,
           content_encoding,
           cap,
           pipelines,
           side,
           content_type,
           Runner.exchange(nil)
         ) do
      {:ok, encoded, decoded, outcomes, new_type, _exchange} ->
        {:ok, encoded, decoded, outcomes, new_type}

      {:unchanged, outcomes, _exchange} ->
        {:unchanged, outcomes}

      {:skip, reason} ->
        {:skip, reason}
    end
  end

  @doc """
  `rewrite/6` within the exchange (`Pipelines.Runner.exchange/1`) the codec
  holds for the request: the steps see it and may write its variables and
  the head of this side's message. Every result but `{:skip, reason}`
  carries the exchange after the steps (`{:unchanged, outcomes, exchange}`
  keeps what they wrote besides the body, unless the body went over the
  cap, which undoes the steps). The codec applies a changed head
  (`exchange.request` / `exchange.response`) to the message it forwards.
  When a step answered or failed, the result is `{:unchanged, outcomes,
  exchange}` with the exchange's `stop` set (`Runner.stop/1`): the codec
  serves the answer or fails closed instead of forwarding.
  """
  @spec rewrite(
          binary(),
          String.t() | nil,
          pos_integer(),
          [map()],
          side(),
          String.t() | nil,
          Runner.exchange()
        ) ::
          {:ok, binary(), binary(), step_outcomes(), String.t() | nil, Runner.exchange()}
          | {:unchanged, step_outcomes(), Runner.exchange()}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, cap, pipelines, side, content_type, exchange)
      when is_binary(entity) do
    coding = Compression.normalize_encoding(content_encoding)

    with :ok <- rewritable(coding),
         {:ok, decoded} <- decode(entity, coding, cap) do
      result = Runner.run_body(pipelines, phase(side), decoded, content_type, exchange)

      case {result.body, result.outcomes, result.content_type, result.exchange} do
        # A step answered or failed: the codec acts on the exchange's stop
        # (`Runner.stop/1`); the body goes nowhere as the steps left it.
        {_body, outcomes, _type, new_exchange} when result.status != :cont ->
          {:unchanged, outcomes, new_exchange}

        {^decoded, outcomes, ^content_type, new_exchange} ->
          {:unchanged, outcomes, new_exchange}

        # The cap bounds what is held, so it bounds the result too: a
        # replace or an append can make the body larger than the one read.
        # The original goes on, so every change the steps made is undone.
        {new_body, outcomes, _new_type, _new_exchange} when byte_size(new_body) > cap ->
          Logger.info(
            "Body transformation skipped (#{side}): the rewritten body is " <>
              "#{byte_size(new_body)} bytes, over the #{cap}-byte cap"
          )

          {:unchanged, over_cap(outcomes), exchange}

        # Only the content type changed: the entity goes as it came.
        {^decoded, outcomes, new_type, new_exchange} ->
          {:ok, entity, decoded, outcomes, new_type, new_exchange}

        {new_body, outcomes, new_type, new_exchange} ->
          case encode(new_body, coding) do
            {:ok, encoded} ->
              {:ok, encoded, new_body, outcomes, changed_type(new_type, content_type),
               new_exchange}

            {:skip, reason} ->
              {:skip, reason}
          end
      end
    else
      {:skip, reason} -> unheld(pipelines, side, reason, content_type, exchange)
    end
  end

  @doc """
  What becomes of a body the codec could not hold for the steps (`reason`:
  body transformations off for the tenant, a body over the cap, a coding
  the proxy cannot decode, a request without a body). `{:skip, reason}` as
  before, unless the phase must run without it (`Runner.runs_unheld?/3`):
  a step requires the body (Validate), which then fails, or a step answers
  or fails wherever the walk reaches it (Respond, Fail), which then does.
  The phase runs without the body (`Runner.run_body/6`'s `unheld:`) and the
  result is `{:unchanged, outcomes, exchange}`, with the exchange's stop set
  when a step answered or failed, which the codec acts on as on any body
  step's. The original bytes are never changed.
  """
  @spec unheld([map()], side(), String.t(), String.t() | nil, Runner.exchange() | nil) ::
          {:unchanged, step_outcomes(), Runner.exchange()} | {:skip, String.t()}
  def unheld(pipelines, side, reason, content_type \\ nil, exchange \\ nil),
    do: run_without_body(pipelines, side, reason, content_type, exchange, [])

  @doc """
  `unheld/5` for a message that has no body by the protocol (`reason`: a
  204, a 304, the response to a HEAD): only the steps that answer or fail
  wherever the walk reaches them run, since a step that requires the body
  has none to check.
  """
  @spec bodiless([map()], side(), String.t(), String.t() | nil, Runner.exchange() | nil) ::
          {:unchanged, step_outcomes(), Runner.exchange()} | {:skip, String.t()}
  def bodiless(pipelines, side, reason, content_type \\ nil, exchange \\ nil),
    do: run_without_body(pipelines, side, reason, content_type, exchange, bodiless: true)

  defp run_without_body(pipelines, side, reason, content_type, exchange, opts) do
    phase = phase(side)

    if Runner.runs_unheld?(pipelines, phase, opts) do
      Logger.info(
        "Body #{side} not held (#{reason}); a step must run, so the phase runs without it"
      )

      result =
        Runner.run_body(
          pipelines,
          phase,
          <<>>,
          content_type,
          exchange,
          [unheld: reason] ++ opts
        )

      {:unchanged, result.outcomes, result.exchange}
    else
      {:skip, reason}
    end
  end

  defp changed_type(same, same), do: nil
  defp changed_type(new_type, _content_type), do: new_type

  @doc """
  `headers` with `Content-Type: value` in place of the content type they
  carry: the first such header keeps its place and its name's case, any
  further one goes. Without one, the header is appended, named
  `content-type` when every name in the list is lower case (HTTP/2, a
  lower-cased list) and `Content-Type` otherwise. `nil` leaves the headers
  as they are.
  """
  @spec put_content_type([{String.t(), String.t()}], String.t() | nil) ::
          [{String.t(), String.t()}]
  def put_content_type(headers, nil), do: headers

  def put_content_type(headers, value) when is_list(headers) and is_binary(value) do
    {headers, found?} =
      Enum.flat_map_reduce(headers, false, fn {name, _old} = header, found? ->
        cond do
          String.downcase(to_string(name)) != "content-type" -> {[header], found?}
          found? -> {[], true}
          true -> {[{name, value}], true}
        end
      end)

    if found?, do: headers, else: headers ++ [{content_type_name(headers), value}]
  end

  defp content_type_name(headers) do
    lower? =
      Enum.all?(headers, fn {name, _value} ->
        name = to_string(name)
        name == String.downcase(name)
      end)

    if lower?, do: "content-type", else: "Content-Type"
  end

  # Applied steps had their change undone; failed ones keep their error.
  defp over_cap(outcomes) do
    Enum.map(outcomes, fn pipeline_outcomes ->
      Enum.map(pipeline_outcomes, fn
        %{outcome: :applied} = outcome ->
          %{outcome | outcome: :skipped, summary: %{reason: @over_cap}}

        outcome ->
          outcome
      end)
    end)
  end

  @doc """
  Records what became of one side's body in the execution data the
  recorder writes, for every pipeline in `pipelines` with a step that
  asked for that side. `outcome` is what `rewrite/6` returned for
  `pipelines_for(pipelines, side)`, in that order.

  `summary.body.<side>` says what became of the body. Each step that ran
  gets its outcome in its `summary.steps` entry under the body phase
  (`request_body`, `response_body`), as the response head phase does
  (`Pipelines.StepOutcomes`), and a failed step marks the execution failed
  with its error.
  """
  @spec record_outcome([map()], side(), outcome()) :: [map()]
  def record_outcome(pipelines, side, outcome) when is_list(pipelines) do
    asking = pipelines_for(pipelines, side)
    per_pipeline = per_pipeline_outcome(asking, outcome)

    pipelines
    |> Enum.map(fn pipeline ->
      with {:ok, described} <- Map.fetch(per_pipeline, pipeline_key(pipeline)),
           %{summary: %{} = summary} = execution_data <- Map.get(pipeline, :execution_data) do
        body = summary |> Map.get(:body, %{}) |> Map.put(side, described)

        Map.put(pipeline, :execution_data, %{
          execution_data
          | summary: Map.put(summary, :body, body)
        })
      else
        _ -> pipeline
      end
    end)
    |> StepOutcomes.record(phase(side), step_outcomes(asking, outcome))
  end

  defp step_outcomes(asking, {status, outcomes}) when status in [:applied, :unchanged] do
    asking
    |> Enum.zip(outcomes)
    |> Map.new(fn {pipeline, steps} -> {StepOutcomes.key(pipeline), steps} end)
  end

  defp step_outcomes(_asking, {:skipped, _reason}), do: %{}

  defp per_pipeline_outcome(asking, {:skipped, reason}),
    do: Map.new(asking, &{pipeline_key(&1), %{status: "skipped", reason: reason}})

  defp per_pipeline_outcome(asking, {status, outcomes}) when status in [:applied, :unchanged] do
    asking
    |> Enum.zip(outcomes)
    |> Map.new(fn {pipeline, steps} ->
      {pipeline_key(pipeline), describe(status, steps)}
    end)
  end

  defp describe(status, steps) do
    if over_cap?(steps),
      do: %{status: "skipped", reason: @over_cap},
      else: describe_ran(status, steps)
  end

  defp over_cap?(steps),
    do: Enum.any?(steps, &match?(%{outcome: :skipped, summary: %{reason: @over_cap}}, &1))

  defp describe_ran(status, steps) do
    failed = Enum.filter(steps, &(&1.outcome == :failed))

    base = %{
      status: if(failed == [], do: Atom.to_string(status), else: "failed"),
      skipped:
        steps |> Enum.flat_map(&(get_in(&1, [:summary, :skipped]) || [])) |> describe_skips()
    }

    case failed do
      [] -> base
      [first | _] -> Map.put(base, :error, first.error)
    end
  end

  defp describe_skips(skipped),
    do: Enum.map(skipped, &%{action: Map.get(&1, :action), reason: Map.get(&1, :reason)})

  defp pipeline_key(pipeline), do: StepOutcomes.key(pipeline)

  defp phase(:request), do: :request_body
  defp phase(:response), do: :response_body

  @doc """
  Keeps a rewritten body, decoded, in the pipeline meta the recorder reads
  (`rewritten_bodies`), so the exchange can show the body before and after
  the pipelines. `Streaming.Recording` hands it to the recorder.
  """
  @spec put_rewritten(map(), :request | :response, binary(), String.t() | nil) :: map()
  def put_rewritten(pipeline_meta, side, body, content_type) when is_map(pipeline_meta) do
    entry = %{body: body, content_type: content_type}
    Map.update(pipeline_meta, :rewritten_bodies, %{side => entry}, &Map.put(&1, side, entry))
  end

  defp rewritable(coding) when coding in @rewritable_codings, do: :ok
  defp rewritable(coding), do: {:skip, "content-encoding #{inspect(coding)} cannot be decoded"}

  defp decode(entity, "identity", cap) when byte_size(entity) > cap,
    do: {:skip, "body over the cap"}

  defp decode(entity, coding, cap) do
    case Compression.decompress_capped(entity, coding, cap) do
      {:ok, decoded} when byte_size(decoded) > cap -> {:skip, "body over the cap"}
      {:ok, decoded} -> {:ok, decoded}
      {:error, :decompressed_too_large} -> {:skip, "body over the cap"}
      {:error, reason} -> {:skip, "body cannot be decoded (#{inspect(reason)})"}
    end
  end

  defp encode(body, "identity"), do: {:ok, body}

  defp encode(body, coding) do
    case Compression.compress(body, coding, brotli_quality: @brotli_quality) do
      {:ok, encoded} -> {:ok, encoded}
      {:error, reason} -> {:skip, "body cannot be encoded again (#{inspect(reason)})"}
    end
  end
end
