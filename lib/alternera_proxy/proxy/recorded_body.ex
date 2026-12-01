defmodule AlterneraProxy.Proxy.RecordedBody do
  @moduledoc """
  Reads the request or response body of a recorded exchange in full, as it
  was stored, or says why it cannot.

  An empty body reads as `""`: the recording stores nothing for it, under no
  storage type, and either no bytes crossed the wire (`*_body_size` 0) or
  the recorder decoded what crossed to nothing (`*_body_decompressed`, kept
  on an empty result: a deflate stream of nothing is 8 bytes). Bytes that
  crossed undecoded and were not kept (a streamed body the proxy did not
  capture) are `:none`, whatever the head's coding: `:compressed` is for
  stored bytes.

  A body is readable when the recording kept all of it, decoded. It is not
  when:

    * its capture failed (`storage_type` `capture_failed`);
    * it is not in a pipeline's copy of its linked exchange (`storage_type`
      `not_copied`, `Pipelines.ExchangeSnapshot.build_for_pipeline/1`: the
      copy keeps a text body only);
    * it was recorded only in part (`*_is_truncated`, over the recording
      limit): working on the prefix would show a result the whole body
      would not give. An inline binary body that holds the whole recorded
      size is whole whatever the flag says (older rows flag every binary
      body over 4 KB);
    * it is stored still content-encoded (a `Content-Encoding` other than
      `identity` and `*_body_decompressed` not true): it cannot be read
      without decoding it the way a codec would;
    * its file cannot be read, or lies outside the exchange's tenant
      storage (`BodyStorage.within_tenant_storage?/2`; the path comes from
      a database row and is not trusted), which is logged.

  A body stored inline is read from `*_text_body`, or `*_binary_body` for
  `inline_binary`; a file from `*_body_file_path`. An exchange that names
  no storage type is read from whichever of the three it holds.

  The pipeline editor's preview (`Pipelines.Preview`) and the Changes view
  of a recorded exchange (`AlterneraProxyWeb.Components.ExchangeChanges`,
  the body before the pipelines) read bodies here.
  """

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.HeaderUtils

  @type side :: :request | :response

  @typedoc "Why a body cannot be read."
  @type reason ::
          :none | :capture_failed | :not_copied | :truncated | :compressed | :unreadable

  @doc """
  The body of `side`, `{:ok, body}`, or `{:error, reason}`. `exchange` is
  an `HttpExchange` or a map with its fields.
  """
  @spec read(map(), side()) :: {:ok, binary()} | {:error, reason()}
  def read(exchange, side) when side in [:request, :response] do
    storage = exchange |> Map.get(field(side, "storage_type")) |> to_string()

    cond do
      empty?(exchange, side, storage) -> {:ok, ""}
      nothing_kept?(exchange, side, storage) -> {:error, :none}
      reason = unreadable(exchange, side, storage) -> {:error, reason}
      true -> stored(exchange, side, storage)
    end
  end

  # Nothing kept, and nothing crossed or what crossed was decoded to
  # nothing (see the module's doc).
  defp empty?(exchange, side, storage) do
    nothing_kept?(exchange, side, storage) and
      ((Map.get(exchange, field(side, "body_size")) || 0) == 0 or
         Map.get(exchange, field(side, "body_decompressed")) == true)
  end

  # Nothing stored under no storage type, and not cut.
  defp nothing_kept?(exchange, side, "") do
    Enum.all?(["text_body", "binary_body", "body_file_path"], fn suffix ->
      is_nil(Map.get(exchange, field(side, suffix)))
    end) and Map.get(exchange, field(side, "is_truncated")) != true
  end

  defp nothing_kept?(_exchange, _side, _storage), do: false

  @doc """
  As `read/2`, but a body the recording kept only in part is read too:
  `{:ok, body, truncated?}`, where `body` is the start the recording kept
  when `truncated?` is true. For a view that says so (the Changes view's
  diff of two bodies kept only in part); anything that computes on the
  body uses `read/2`.
  """
  @spec read_start(map(), side()) :: {:ok, binary(), boolean()} | {:error, reason()}
  def read_start(exchange, side) when side in [:request, :response] do
    case read(exchange, side) do
      {:ok, body} ->
        {:ok, body, false}

      {:error, :truncated} ->
        storage = exchange |> Map.get(field(side, "storage_type")) |> to_string()

        with {:ok, body} <- stored(exchange, side, storage), do: {:ok, body, true}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The reason as a predicate, for a sentence whose subject is the body
  (`"the body " <> describe(reason)`).
  """
  @spec describe(reason()) :: String.t()
  def describe(:none), do: "was not recorded"
  def describe(:capture_failed), do: "could not be stored when it was recorded"

  def describe(:not_copied),
    do: "is not in the copy of the exchange (the copy keeps a text body only)"

  def describe(:truncated), do: "was recorded only in part (over the recording limit)"
  def describe(:compressed), do: "is stored compressed"
  def describe(:unreadable), do: "could not be read"

  defp unreadable(exchange, side, storage) do
    cond do
      storage == "capture_failed" ->
        :capture_failed

      storage == "not_copied" ->
        :not_copied

      Map.get(exchange, field(side, "is_truncated")) == true and
          not whole_binary?(exchange, side, storage) ->
        :truncated

      encoded?(Map.get(exchange, field(side, "headers"))) and
          Map.get(exchange, field(side, "body_decompressed")) != true ->
        :compressed

      true ->
        nil
    end
  end

  # An inline binary body that holds as many bytes as the recorded size was
  # kept whole: a cut, at the inline threshold or at a smaller Max body
  # size, keeps fewer. Rows recorded before the fix in
  # `BodyStorage.store_inline/6` carry `is_truncated` on every binary body
  # over 4 KB, the monitor's hex view's limit, although nothing was cut.
  defp whole_binary?(exchange, side, "inline_binary") do
    case Map.get(exchange, field(side, "binary_body")) do
      body when is_binary(body) ->
        byte_size(body) == Map.get(exchange, field(side, "body_size"))

      _none ->
        false
    end
  end

  defp whole_binary?(_exchange, _side, _storage), do: false

  defp stored(exchange, side, "file"), do: read_file(exchange, side)

  defp stored(exchange, side, "inline_binary"),
    do: present(Map.get(exchange, field(side, "binary_body")))

  defp stored(exchange, side, "inline_text"),
    do: present(Map.get(exchange, field(side, "text_body")))

  defp stored(exchange, side, _unnamed) do
    text = Map.get(exchange, field(side, "text_body"))
    binary = Map.get(exchange, field(side, "binary_body"))

    cond do
      is_binary(text) -> {:ok, text}
      is_binary(binary) -> {:ok, binary}
      is_binary(Map.get(exchange, field(side, "body_file_path"))) -> read_file(exchange, side)
      true -> {:error, :none}
    end
  end

  defp present(body) when is_binary(body), do: {:ok, body}
  defp present(_none), do: {:error, :none}

  defp read_file(exchange, side) do
    path = Map.get(exchange, field(side, "body_file_path"))
    tenant_id = Map.get(exchange, :tenant_id)

    cond do
      not is_binary(path) ->
        {:error, :none}

      BodyStorage.within_tenant_storage?(path, tenant_id) ->
        case BodyStorage.retrieve_body(%{storage_type: :file, file_path: path}) do
          {:ok, body} ->
            {:ok, body}

          {:error, reason} ->
            Logger.warning(
              "Recorded #{side} body file #{path} of exchange #{inspect(Map.get(exchange, :id))} " <>
                "could not be read: #{inspect(reason)}"
            )

            {:error, :unreadable}
        end

      true ->
        Logger.error(
          "Recorded #{side} body file #{path} of exchange #{inspect(Map.get(exchange, :id))} " <>
            "is outside tenant #{inspect(tenant_id)}'s storage; refused"
        )

        {:error, :unreadable}
    end
  end

  defp field(side, suffix), do: :"#{side}_#{suffix}"

  defp encoded?(headers) when is_map(headers) do
    Enum.any?(headers, fn {name, value} ->
      HeaderUtils.lower?(to_string(name), "content-encoding") and
        String.downcase(String.trim(header_value(value))) not in ["", "identity"]
    end)
  end

  defp encoded?(_headers), do: false

  defp header_value(values) when is_list(values), do: Enum.map_join(values, ", ", &to_string/1)
  defp header_value(value), do: to_string(value)
end
