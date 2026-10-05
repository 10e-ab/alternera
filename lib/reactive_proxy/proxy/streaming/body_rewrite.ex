defmodule ReactiveProxy.Proxy.Streaming.BodyRewrite do
  @moduledoc """
  Rewrites a held request or response body by running the body phase of
  the applied pipelines' steps (`Pipelines.Runner.run_body/3`).

  The codec hands over the entity body: the bytes between the head and the
  end of the message with any chunked framing removed, still in its
  `Content-Encoding`. It is decoded, within the tenant's
  `body_inspect_max_bytes`, transformed, and encoded again with the same
  coding, so the receiver gets what it would have got from the sender, with
  the pipelines' change applied. The codec then frames it with a new
  `Content-Length`.

  A body is not rewritten (`{:skip, reason}`) when its coding is one the
  proxy cannot decode (an unknown coding, or several), when it decodes to
  more than the cap, when the transformations would make it larger than
  the cap, when it is not a complete encoded stream, or when it
  cannot be encoded again. The codec then forwards the original bytes, and
  the pipeline execution records the reason (`record_outcome/3`).
  """

  alias ReactiveProxy.Compression
  alias ReactiveProxy.Pipelines.Runner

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
  The applied pipelines that have a step asking for this side's body. `[]`
  means the body need not be held for them.
  """
  @spec pipelines_for([map()], side()) :: [map()]
  def pipelines_for(pipelines, side) when is_list(pipelines) do
    phase = phase(side)
    Enum.filter(pipelines, &Runner.needs_phase?([&1], phase))
  end

  def pipelines_for(_pipelines, _side), do: []

  @doc """
  Rewrites `entity`, encoded with `content_encoding` (a header value, or
  nil), within `cap` decoded bytes, by running the body phase of the given
  pipelines' steps (`Pipelines.Runner.run_body/3`) on the decoded body.

  Returns `{:ok, new_entity, rewritten, outcomes}` with the encoded result
  and the decoded one (what the recording shows as the body after the
  pipelines), `{:unchanged, outcomes}` when the steps leave the body as it
  was (forward the original bytes), or `{:skip, reason}`.
  """
  @spec rewrite(binary(), String.t() | nil, pos_integer(), [map()], side()) ::
          {:ok, binary(), binary(), step_outcomes()}
          | {:unchanged, step_outcomes()}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, cap, pipelines, side) when is_binary(entity) do
    coding = Compression.normalize_encoding(content_encoding)

    with :ok <- rewritable(coding),
         {:ok, decoded} <- decode(entity, coding, cap) do
      case Runner.run_body(pipelines, phase(side), decoded) do
        {^decoded, outcomes} ->
          {:unchanged, outcomes}

        # The cap bounds what is held, so it bounds the result too: a
        # replace or an append can make the body larger than the one read.
        {new_body, _outcomes} when byte_size(new_body) > cap ->
          {:skip, "rewritten body over the cap"}

        {new_body, outcomes} ->
          case encode(new_body, coding) do
            {:ok, encoded} -> {:ok, encoded, new_body, outcomes}
            {:skip, reason} -> {:skip, reason}
          end
      end
    end
  end

  @doc """
  Records what became of one side's body in the execution data the
  recorder writes (`summary.body`), for every pipeline in `pipelines` with a
  step that asked for that side. `outcome` is what `rewrite/5` returned for
  `pipelines_for(pipelines, side)`, in that order.
  """
  @spec record_outcome([map()], side(), outcome()) :: [map()]
  def record_outcome(pipelines, side, outcome) when is_list(pipelines) do
    asking = pipelines_for(pipelines, side)
    per_pipeline = per_pipeline_outcome(asking, outcome)

    Enum.map(pipelines, fn pipeline ->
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
  end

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

  defp pipeline_key(pipeline), do: Map.get(pipeline, :id)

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
