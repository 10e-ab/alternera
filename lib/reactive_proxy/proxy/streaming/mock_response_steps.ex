defmodule ReactiveProxy.Proxy.Streaming.MockResponseSteps do
  @moduledoc """
  Runs the matched pipelines' response steps on a mock's answer, so a mock
  and an upstream answer the same request the same way: request steps,
  matching, the upstream or the mock answers, the response steps, the
  client.

  The codecs that serve mocks (`H1PoolForwarder`, `H2HolderCodec`) hand over
  the mock response as they are about to send it: its status, its header
  list (framing headers already gone) and its whole body, after the
  serve-time re-compression. The header phase runs first
  (`ResponsePipelineTransforms.apply_recorded/2`), then the body phase
  (`BodyRewrite.rewrite/6`) under the gates an upstream response passes:
  the tenant's `body_transformations_enabled`, a body to rewrite (not a
  `HEAD`, a `204` or a `304`, not empty), not a `206`, not an event
  stream, and the tenant's `body_inspect_max_bytes`. A compressed body is
  decoded, rewritten and encoded again with the same coding.

  The pipeline meta comes back with what the recorder writes for an
  upstream exchange: the steps' outcomes on each pipeline execution, the
  headers before the steps in `original_response` when a step changed
  them (a body step that set the content type included: the headers come
  back with it, `BodyRewrite.put_content_type/2`), and the rewritten body,
  decoded, in `rewritten_bodies`. The exchange the meta holds
  (`Pipelines.Runner.exchange/1`) goes through both phases and comes back
  with what the steps wrote; a body step's header writes go on the mock's
  head (`ExchangeHeads`). A head step that answers or fails
  (`Pipelines.Runner.stop/1` on the exchange that comes back) ends the
  phase before the body steps; the codec sends what the stop says
  (`Streaming.LocalAnswer`). The codec
  records the mock's own body as the response body, the way it records the
  upstream's.
  """

  require Logger

  alias ReactiveProxy.Pipelines.Runner
  alias ReactiveProxy.Pipelines.StepOutcomes
  alias ReactiveProxy.Proxy.OriginalResponse
  alias ReactiveProxy.Proxy.Streaming.BodyRewrite
  alias ReactiveProxy.Proxy.Streaming.ExchangeHeads
  alias ReactiveProxy.Proxy.Streaming.ResponsePipelineTransforms

  @type headers :: [{String.t(), String.t()}]

  @doc """
  Applies the response steps of `pipeline_meta`'s applied pipelines to a
  mock response. Returns `{pipeline_meta, headers, body}`: the headers and
  body to send, and the meta to record. Without applied pipelines, or
  without a body in memory, the response comes back as it was.

  Options: `:tenant_id`, `:status` (integer), `:method`, `:cap` (decoded
  bytes a body may hold), `:label` (a log prefix), `:lowercase_names`
  (HTTP/2: a header a step adds is named in lower case).
  """
  @spec apply(map() | nil, headers(), binary() | term(), keyword()) ::
          {map() | nil, headers(), binary() | term()}
  def apply(%{applied_pipelines: [_ | _] = applied} = pipeline_meta, headers, body, opts)
      when is_binary(body) do
    {new_headers, outcomes, exchange} =
      ResponsePipelineTransforms.apply_recorded(headers, applied, exchange_of(pipeline_meta))

    pipeline_meta =
      pipeline_meta
      |> update_pipelines(&StepOutcomes.record(&1, :response, outcomes))
      |> put_exchange(exchange)

    # A head step that answered or failed ends the phase: no body step
    # runs, and the codec sends what the stop says.
    {pipeline_meta, final_headers, body} =
      case Runner.stop(exchange) do
        nil -> rewrite_body(pipeline_meta, new_headers, body, opts)
        _stop -> {pipeline_meta, new_headers, body}
      end

    {put_original_response(pipeline_meta, headers, final_headers), final_headers, body}
  end

  def apply(pipeline_meta, headers, body, _opts), do: {pipeline_meta, headers, body}

  defp exchange_of(pipeline_meta), do: Map.get(pipeline_meta, :exchange) || Runner.exchange(nil)

  # Kept only where the meta holds one (a step uses it).
  defp put_exchange(%{exchange: %{}} = pipeline_meta, exchange),
    do: %{pipeline_meta | exchange: exchange}

  defp put_exchange(pipeline_meta, _exchange), do: pipeline_meta

  defp head_changes(before, after_phase) do
    case {before.response, after_phase.response} do
      {%{} = old, %{} = new} ->
        ExchangeHeads.changes(Map.get(old, :headers), Map.get(new, :headers))

      _ ->
        []
    end
  end

  defp rewrite_body(pipeline_meta, headers, body, opts) do
    case BodyRewrite.pipelines_for(pipeline_meta.applied_pipelines, :response) do
      [] ->
        {pipeline_meta, headers, body}

      pipelines ->
        case skip_reason(headers, body, opts) do
          nil ->
            run_rewrite(pipeline_meta, pipelines, headers, body, opts)

          # Nothing to check; only a Respond or Fail after a body step runs,
          # and the caller answers from the exchange's stop.
          "response has no body" = reason ->
            without_body(pipeline_meta, pipelines, headers, body, reason, &BodyRewrite.bodiless/5)

          # A step that requires the body (Validate) fails instead of being
          # skipped; the caller answers from the exchange's stop.
          reason ->
            without_body(pipeline_meta, pipelines, headers, body, reason, &BodyRewrite.unheld/5)
        end
    end
  end

  defp without_body(pipeline_meta, pipelines, headers, body, reason, run) do
    content_type = header_value(headers, "content-type")

    case run.(pipelines, :response, reason, content_type, exchange_of(pipeline_meta)) do
      {:skip, reason} ->
        {record_outcome(pipeline_meta, {:skipped, reason}), headers, body}

      {:unchanged, outcomes, exchange} ->
        meta =
          pipeline_meta
          |> record_outcome({:unchanged, outcomes})
          |> put_exchange(exchange)

        {meta, headers, body}
    end
  end

  defp skip_reason(headers, body, opts) do
    status = Keyword.get(opts, :status)

    cond do
      not ReactiveProxy.Settings.body_transformations_enabled?(Keyword.get(opts, :tenant_id)) ->
        "body transformations are off for this tenant"

      Keyword.get(opts, :method) == "HEAD" or status in [204, 304] or body == <<>> ->
        "response has no body"

      status == 206 ->
        "partial content"

      event_stream?(headers) ->
        "event stream"

      true ->
        nil
    end
  end

  defp run_rewrite(pipeline_meta, pipelines, headers, body, opts) do
    encoding = header_value(headers, "content-encoding")
    content_type = header_value(headers, "content-type")
    # `cap` is the tenant's; a pipeline's body limit raises it
    # (`BodyRewrite.hold_cap/3`). The mock's whole body is in hand already.
    hold = BodyRewrite.hold_cap(pipelines, :response, Keyword.fetch!(opts, :cap))
    exchange = exchange_of(pipeline_meta)
    head_opts = [lowercase_names: Keyword.get(opts, :lowercase_names, false)]

    case BodyRewrite.rewrite(body, encoding, hold, pipelines, :response, content_type, exchange) do
      {:ok, new_body, rewritten, outcomes, new_type, new_exchange} ->
        pipeline_meta =
          pipeline_meta
          |> record_outcome({:applied, outcomes})
          |> BodyRewrite.put_rewritten(:response, rewritten, new_type || content_type)
          |> put_exchange(new_exchange)

        headers =
          headers
          |> BodyRewrite.put_content_type(new_type)
          |> ExchangeHeads.apply(head_changes(exchange, new_exchange), head_opts)

        {pipeline_meta, headers, new_body}

      {:unchanged, outcomes, new_exchange} ->
        pipeline_meta =
          pipeline_meta
          |> record_outcome({:unchanged, outcomes})
          |> put_exchange(new_exchange)

        {pipeline_meta,
         ExchangeHeads.apply(headers, head_changes(exchange, new_exchange), head_opts), body}

      {:skip, reason} ->
        Logger.info(
          "[#{Keyword.get(opts, :label, "MockResponseSteps")}] mock response body " <>
            "transformation skipped: #{reason}"
        )

        {record_outcome(pipeline_meta, {:skipped, reason}), headers, body}
    end
  end

  defp record_outcome(pipeline_meta, outcome),
    do: update_pipelines(pipeline_meta, &BodyRewrite.record_outcome(&1, :response, outcome))

  # Both lists the recorder may read carry the executions.
  defp update_pipelines(pipeline_meta, fun) do
    pipeline_meta
    |> Map.update(:applied_pipelines, [], fun)
    |> Map.update(:matching_pipelines, [], fun)
  end

  defp put_original_response(pipeline_meta, before_headers, after_headers) do
    case OriginalResponse.changed(before_headers, after_headers) do
      nil -> pipeline_meta
      original -> Map.put(pipeline_meta, :original_response, original)
    end
  end

  defp event_stream?(headers) do
    case header_value(headers, "content-type") do
      nil -> false
      value -> value |> String.downcase() |> String.starts_with?("text/event-stream")
    end
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end
end
