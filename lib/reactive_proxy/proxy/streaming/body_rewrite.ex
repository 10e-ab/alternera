defmodule ReactiveProxy.Proxy.Streaming.BodyRewrite do
  @moduledoc """
  Rewrites a held request or response body with a routing rule's body
  transformations (`RoutingRules.BodyTransform`).

  The codec hands over the entity body: the bytes between the head and the
  end of the message with any chunked framing removed, still in its
  `Content-Encoding`. It is decoded, within the tenant's
  `body_inspect_max_bytes`, transformed, and encoded again with the same
  coding, so the receiver gets what it would have got from the sender, with
  the rule's change applied. The codec then frames it with a new
  `Content-Length`.

  A body is not rewritten (`{:skip, reason}`) when its coding is one the
  proxy cannot decode (an unknown coding, or several), when it decodes to
  more than the cap, when the transformations would make it larger than
  the cap, when it is not a complete encoded stream, or when it
  cannot be encoded again. The codec then forwards the original bytes, and
  the rule execution records the reason (`record_outcome/3`).
  """

  alias ReactiveProxy.Compression
  alias ReactiveProxy.RoutingRules.BodyTransform

  @rewritable_codings ~w(identity gzip x-gzip deflate br zstd)

  # The first compression of a body happens on the request path, so brotli
  # is run at a CDN-style quality rather than the library's slow maximum
  # (the same reasoning as the mock serve-time re-compression).
  @brotli_quality 5

  @type outcome ::
          {:applied, [BodyTransform.skip()]}
          | {:unchanged, [BodyTransform.skip()]}
          | {:skipped, String.t()}

  @doc """
  Rewrites `entity`, encoded with `content_encoding` (a header value, or
  nil), within `cap` decoded bytes.

  Returns `{:ok, new_entity, rewritten, skipped}` with the encoded result
  and the decoded one (what the recording shows as the body after rules),
  `{:unchanged, skipped}` when the transformations leave the body as it was
  (forward the original bytes), or `{:skip, reason}`.
  """
  @spec rewrite(binary(), String.t() | nil, pos_integer(), [map()]) ::
          {:ok, binary(), binary(), [BodyTransform.skip()]}
          | {:unchanged, [BodyTransform.skip()]}
          | {:skip, String.t()}
  def rewrite(entity, content_encoding, cap, transformations) when is_binary(entity) do
    coding = Compression.normalize_encoding(content_encoding)

    with :ok <- rewritable(coding),
         {:ok, decoded} <- decode(entity, coding, cap) do
      case BodyTransform.apply(decoded, transformations) do
        {^decoded, skipped} ->
          {:unchanged, skipped}

        # The cap bounds what is held, so it bounds the result too: a
        # replace or an append can make the body larger than the one read.
        {new_body, _skipped} when byte_size(new_body) > cap ->
          {:skip, "rewritten body over the cap"}

        {new_body, skipped} ->
          case encode(new_body, coding) do
            {:ok, encoded} -> {:ok, encoded, new_body, skipped}
            {:skip, reason} -> {:skip, reason}
          end
      end
    end
  end

  @doc """
  Records what became of the rules' body transformations on one side in the
  rule execution data the recorder writes (`transformations_applied.body`),
  for every rule in `rules` that has body transformations on that side.
  """
  @spec record_outcome([map()], :request | :response, outcome()) :: [map()]
  def record_outcome(rules, side, outcome) when is_list(rules) do
    Enum.map(rules, fn rule ->
      with [_ | _] <- BodyTransform.for_rules([rule], side),
           %{transformations_applied: %{} = applied} = execution_data <-
             Map.get(rule, :execution_data) do
        body = applied |> Map.get(:body, %{}) |> Map.put(side, describe(outcome))

        Map.put(rule, :execution_data, %{
          execution_data
          | transformations_applied: Map.put(applied, :body, body)
        })
      else
        _ -> rule
      end
    end)
  end

  @doc """
  Keeps a rewritten body, decoded, in the rule meta the recorder reads
  (`rewritten_bodies`), so the exchange can show the body before and after
  the rules. `Streaming.Recording` hands it to the recorder.
  """
  @spec put_rewritten(map(), :request | :response, binary(), String.t() | nil) :: map()
  def put_rewritten(rule_meta, side, body, content_type) when is_map(rule_meta) do
    entry = %{body: body, content_type: content_type}
    Map.update(rule_meta, :rewritten_bodies, %{side => entry}, &Map.put(&1, side, entry))
  end

  defp describe({:applied, skipped}), do: %{status: "applied", skipped: describe_skips(skipped)}

  defp describe({:unchanged, skipped}),
    do: %{status: "unchanged", skipped: describe_skips(skipped)}

  defp describe({:skipped, reason}), do: %{status: "skipped", reason: reason}

  defp describe_skips(skipped), do: Enum.map(skipped, &%{action: &1.action, reason: &1.reason})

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
