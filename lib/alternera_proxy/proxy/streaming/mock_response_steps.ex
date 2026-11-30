defmodule AlterneraProxy.Proxy.Streaming.MockResponseSteps do
  @moduledoc """
  Runs the matched pipelines' response steps on a mock's answer, so a mock
  and an upstream answer the same request the same way: request steps,
  matching, the upstream or the mock answers, the response steps, the
  client.

  The codecs that serve mocks (`H1PoolForwarder`, `H2HolderCodec`) hand over
  the mock response as they are about to send it: its status, its header
  list (framing headers already gone) and its whole body, after the
  serve-time re-compression; the body is a binary, or a `Plugin.Body`
  handle (a response cache's hit of a body kept in a file), which the body
  steps get under the usual hold: within it the body is read and held,
  past it they run without the body (`BodyRewrite.unheld/5`). The header phase runs first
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

  alias AlterneraProxy.HeaderUtils
  alias AlterneraProxy.Plugin.Body
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.ExchangeMetadata
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.Proxy.OriginalResponse
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite.Unheld
  alias AlterneraProxy.Proxy.Streaming.ExchangeHeads
  alias AlterneraProxy.Proxy.Streaming.ResponsePipelineTransforms

  require Body

  @type headers :: [{String.t(), String.t()}]

  @doc """
  Applies the response steps of the exchange metadata's applied pipelines
  (`ExchangeMetadata`) to a mock response. Returns `{metadata, headers, body}`: the headers and
  body to send, and the meta to record. Without applied pipelines, or
  without a body in memory, the response comes back as it was.

  Options: `:tenant_id`, `:status` (integer), `:method`, `:cap` (decoded
  bytes a body may hold), `:label` (a log prefix), `:lowercase_names`
  (HTTP/2: a header a step adds is named in lower case), `:exchange_id`
  (the exchange's record id, which names a held body's spool file).

  A rewritten body the steps leave in a file other than the one served
  (a compressed body whose content type alone a step changed: the
  recording's decoded copy) is the caller's to release once the recording
  is emitted (`rewritten_file/2`).
  """
  @spec apply(map() | nil, headers(), binary() | term(), keyword()) ::
          {map() | nil, headers(), binary() | term()}
  def apply(%ExchangeMetadata{pipelines: [_ | _] = applied} = meta, headers, body, opts)
      when Body.is_body(body) do
    # A stop the exchange arrives with is the request side's (a pipeline's
    # answer, made in the request body phase), which the codec is acting
    # on: only a stop the response steps leave ends the phase below. The
    # head phase clears it when it runs, but it does not run when no step
    # asks for the head (an After holding only a Validate), and the body
    # steps were then skipped.
    arriving = meta |> exchange_of() |> PipelineHook.clear_stop()

    # The status goes with the head: a step reads it, a Close reports it.
    {new_headers, outcomes, exchange} =
      ResponsePipelineTransforms.apply_recorded(
        headers,
        applied,
        arriving,
        Keyword.get(opts, :status)
      )

    # A Response cache step's Close kept this answer: it is stored with
    # the body as it reached the Close, before the body steps.
    exchange = PipelineHook.store_local_fills(exchange, body)

    meta =
      meta
      |> update_pipelines(&PipelineHook.record_outcomes(&1, :response, outcomes))
      |> put_exchange(exchange)

    # A head step that answered or failed ends the phase: no body step
    # runs, and the codec sends what the stop says.
    {meta, final_headers, body} =
      case PipelineHook.stop(exchange) do
        nil -> rewrite_body(meta, new_headers, body, opts)
        _stop -> {meta, new_headers, body}
      end

    {put_original_response(meta, headers, final_headers), final_headers, body}
  end

  def apply(meta, headers, body, _opts), do: {meta, headers, body}

  @doc """
  The rewritten response body `apply/4` left on `meta` in a file that is
  not `served` (the body sent), or nil: the caller releases it
  (`BodySpool.release_body/2`) once the recording, which links it
  (`Streaming.Recording`), is emitted.
  """
  @spec rewritten_file(map() | nil, term()) :: Body.t() | nil
  def rewritten_file(%ExchangeMetadata{rewritten_bodies: %{response: %{body: body}}}, served) do
    if Body.file?(body) and body != served, do: body
  end

  def rewritten_file(_meta, _served), do: nil

  defp exchange_of(meta), do: ExchangeMetadata.exchange(meta)

  # Kept only where the metadata holds one (a step uses it); the parts its
  # steps wrote secrets into go on the metadata either way.
  defp put_exchange(meta, exchange),
    do: ExchangeMetadata.update_exchange(meta, exchange)

  defp head_changes(before, after_phase) do
    case {before.response, after_phase.response} do
      {%{} = old, %{} = new} ->
        ExchangeHeads.changes(Map.get(old, :headers), Map.get(new, :headers))

      _ ->
        []
    end
  end

  defp rewrite_body(meta, headers, body, opts) do
    case BodyRewrite.pipelines_for(meta.pipelines, :response) do
      [] ->
        {meta, headers, body}

      pipelines ->
        case skip_reason(headers, body, opts) do
          nil ->
            stream_file(meta, pipelines, headers, body, opts) ||
              run_rewrite(meta, pipelines, headers, body, opts)

          # Nothing to check; only a Respond or Fail after a body step runs,
          # and the caller answers from the exchange's stop.
          %Unheld{kind: :absent} = unheld ->
            without_body(meta, pipelines, headers, body, unheld, &BodyRewrite.bodiless/5)

          # A step that requires the body (Validate) fails instead of being
          # skipped; the caller answers from the exchange's stop.
          unheld ->
            without_body(meta, pipelines, headers, body, unheld, &BodyRewrite.unheld/5)
        end
    end
  end

  defp without_body(meta, pipelines, headers, body, reason, run) do
    content_type = header_value(headers, "content-type")

    case run.(pipelines, :response, reason, content_type, exchange_of(meta)) do
      {:skip, reason} ->
        {record_outcome(meta, {:skipped, reason}), headers, body}

      {:unchanged, outcomes, exchange} ->
        meta =
          meta
          |> record_outcome({:unchanged, outcomes})
          |> put_exchange(exchange)

        {meta, headers, body}
    end
  end

  defp skip_reason(headers, body, opts) do
    status = Keyword.get(opts, :status)

    cond do
      # A response without a body has nothing to hold, whatever the
      # setting: its body steps are skipped, never refused.
      Keyword.get(opts, :method) == "HEAD" or status in [204, 304] or body_size(body) == 0 ->
        Unheld.no_body(:response)

      not AlterneraProxy.Settings.body_transformations_enabled?(Keyword.get(opts, :tenant_id)) ->
        Unheld.transformations_off()

      status == 206 ->
        Unheld.partial()

      event_stream?(headers) ->
        Unheld.event_stream(header_value(headers, "content-type"))

      true ->
        nil
    end
  end

  # A body in a file past the hold (a response cache's hit, spec 062 S4,
  # FR-039a) whose steps all stream goes through their filters, as the
  # upstream's body would have: the output is spooled, and the codec sends
  # the spool. A filter that fails leaves a stop, so the codec fails closed
  # (nothing was sent yet). Nil when the body is within the hold or a step
  # holds: the usual rewrite then holds it or runs without it.
  defp stream_file(meta, pipelines, headers, {:file, _path, size} = body, opts) do
    hold = BodyRewrite.hold_cap(pipelines, :response, Keyword.fetch!(opts, :cap))
    content_type = header_value(headers, "content-type")
    exchange = exchange_of(meta)

    with true <- size > hold.cap,
         {:stream, plan} <-
           BodyRewrite.stream_or_hold(
             pipelines,
             :response,
             header_value(headers, "content-encoding"),
             content_type,
             exchange,
             hold: hold
           ) do
      spool = BodySpool.open(spool_opts(meta, content_type, opts))

      case run_filters(plan, body, spool) do
        {:ok, out, summaries} ->
          outcomes = PipelineHook.stream_outcomes(plan.outcomes, summaries)
          type = plan.content_type || content_type

          meta =
            meta
            |> record_outcome({:streamed, outcomes})
            |> BodyRewrite.put_rewritten(:response, out, type)
            |> put_exchange(plan.exchange)

          headers =
            headers
            |> BodyRewrite.put_content_type(plan.content_type)
            |> ExchangeHeads.apply(head_changes(exchange, plan.exchange),
              lowercase_names: Keyword.get(opts, :lowercase_names, false)
            )

          {meta, headers, out}

        {:error, failure} ->
          {_outcomes, stop} = PipelineHook.stream_failed(plan.outcomes, failure)
          stop = with_fail_closed_answer(stop, exchange, plan.content_type || content_type)
          {meta, _termination} = BodyRewrite.record_stream_failure(meta, :response, plan, failure)
          {put_exchange(meta, Map.put(exchange_of(meta) || %{}, :stop, stop)), headers, body}

        # Nowhere to put the output: the usual rewrite runs without the body.
        :spool_failed ->
          nil
      end
    else
      _held -> nil
    end
  end

  defp stream_file(_meta, _pipelines, _headers, _body, _opts), do: nil

  # Nothing went out yet, so the codec answers the stop with the pipeline
  # error answer (`LocalAnswer.for_stop/1`): stamped here as every error
  # stop is (`Runner.fail_closed_answer/3`).
  defp with_fail_closed_answer(%{error: error} = stop, exchange, content_type) do
    request = Map.get(exchange || %{}, :request)
    type = PipelineHook.fail_closed_type(request, nil, content_type)

    stop
    |> Map.put(:fail_closed_type, type)
    |> Map.put(:fail_closed_answer, PipelineHook.fail_closed_answer(error, request, type))
  end

  # The filters over the body, their output into `spool`. The runner's
  # own results are bare 2-tuples, which a `with` would confuse with
  # `{:error, failure}`: each is tagged (`tag/1`).
  defp run_filters(plan, body, spool) do
    with {:ok, first, filters} <- tag(PipelineHook.stream_start(plan.filters)),
         {:ok, spool} <- spool |> BodySpool.feed(first) |> aborting(filters),
         {:ok, spool, filters} <- filter_pieces(Body.stream(body), spool, filters),
         {:ok, last, summaries} <- tag(PipelineHook.stream_finish(filters)),
         {:ok, spool} <- BodySpool.feed(spool, last),
         {:ok, out} <- BodySpool.to_body(spool) do
      {:ok, out, summaries}
    else
      {:error, %{} = failure} ->
        BodySpool.discard(spool)
        {:error, failure}

      spool_failed ->
        BodySpool.discard(spool)

        Logger.error(
          "[MockResponseSteps] the streamed body steps' output could not be spooled: " <>
            inspect(spool_failed)
        )

        :spool_failed
    end
  end

  defp filter_pieces(pieces, spool, filters) do
    Enum.reduce_while(pieces, {:ok, spool, filters}, fn piece, {:ok, spool, filters} ->
      with {:ok, out, filters} <- tag(PipelineHook.stream_chunk(filters, piece)),
           {:ok, spool} <- spool |> BodySpool.feed(out) |> aborting(filters) do
        {:cont, {:ok, spool, filters}}
      else
        error -> {:halt, error}
      end
    end)
  end

  # The spool failed before the filters finished: they free what they hold
  # (`Runner.stream_abort/2`). A filter that failed was aborted where it
  # failed.
  defp aborting({:ok, _spool} = fed, _filters), do: fed

  defp aborting(failed, filters) do
    PipelineHook.stream_abort(filters, "the body's output could not be spooled")
    failed
  end

  defp tag({:error, _failure} = error), do: error
  defp tag({out, rest}), do: {:ok, out, rest}

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(body), do: Body.size(body)

  defp run_rewrite(meta, pipelines, headers, body, opts) do
    content_type = header_value(headers, "content-type")
    # `cap` is the tenant's; a pipeline's body limit raises it
    # (`BodyRewrite.hold_cap/3`). The mock's whole body is in hand already;
    # the spool takes a compressed one decoded, so a hold at the ceiling
    # reaches it (`BodyRewrite.cap_bytes/1`) and the decoded body is on
    # disk past the threshold, as a codec's is.
    hold =
      pipelines
      |> BodyRewrite.hold_cap(:response, Keyword.fetch!(opts, :cap))
      |> Map.put(:spool, spool_opts(meta, content_type, opts))

    # The hold claims from the instance's held-bytes budget as a codec's
    # does (`BodyRewrite.claim_hold/2`): with the spool, at most its
    # threshold. A refused claim leaves the body not held, as there.
    case BodyRewrite.claim_hold(hold, body_size(body)) do
      {:ok, claim, hold} ->
        try do
          rewrite_held(meta, pipelines, headers, body, hold, opts)
        after
          HeldBytesBudget.release(claim)
        end

      {:error, :budget_exhausted} ->
        without_body(meta, pipelines, headers, body, Unheld.budget(), &BodyRewrite.unheld/5)
    end
  end

  defp rewrite_held(meta, pipelines, headers, body, hold, opts) do
    encoding = header_value(headers, "content-encoding")
    content_type = header_value(headers, "content-type")
    exchange = exchange_of(meta)
    head_opts = [lowercase_names: Keyword.get(opts, :lowercase_names, false)]

    case BodyRewrite.rewrite(body, encoding, hold, pipelines, :response, content_type, exchange) do
      {:ok, new_body, rewritten, outcomes, new_type, new_exchange} ->
        meta =
          meta
          |> record_outcome({:applied, outcomes})
          |> BodyRewrite.put_rewritten(:response, rewritten, new_type || content_type)
          |> put_exchange(new_exchange)

        headers =
          headers
          |> BodyRewrite.put_content_type(new_type)
          |> ExchangeHeads.apply(head_changes(exchange, new_exchange), head_opts)

        {meta, headers, new_body}

      {:unchanged, outcomes, new_exchange} ->
        meta =
          meta
          |> record_outcome({:unchanged, outcomes})
          |> put_exchange(new_exchange)

        {meta, ExchangeHeads.apply(headers, head_changes(exchange, new_exchange), head_opts),
         body}

      {:skip, reason} ->
        Logger.info(
          "[#{Keyword.get(opts, :label, "MockResponseSteps")}] mock response body " <>
            "transformation skipped: #{reason}"
        )

        {record_outcome(meta, {:skipped, reason}), headers, body}
    end
  end

  # Where a body the steps get spools (`Proxy.BodySpool`): named for the
  # exchange the codec records (`:exchange_id`), or for a `hit` id of its
  # own when the caller has none.
  defp spool_opts(meta, content_type, opts) do
    tenant_id = Keyword.get(opts, :tenant_id)

    [
      exchange_id: Keyword.get(opts, :exchange_id) || "hit#{System.unique_integer([:positive])}",
      side: "response",
      threshold: BodySpool.threshold(meta, tenant_id),
      tenant_id: tenant_id,
      content_type: content_type
    ]
  end

  defp record_outcome(meta, outcome),
    do: BodyRewrite.record_on(meta, :response, outcome)

  defp update_pipelines(meta, fun), do: ExchangeMetadata.update_pipelines(meta, fun)

  defp put_original_response(meta, before_headers, after_headers) do
    case OriginalResponse.changed(before_headers, after_headers) do
      nil -> meta
      original -> %{meta | original_response: original}
    end
  end

  defp event_stream?(headers) do
    case header_value(headers, "content-type") do
      nil -> false
      value -> value |> String.downcase() |> String.starts_with?("text/event-stream")
    end
  end

  defp header_value(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if HeaderUtils.lower?(k, name), do: v end)
  end
end
