defmodule ReactiveProxy.Proxy.RewrittenBodies do
  @moduledoc """
  Reads the bodies a pipeline's body transformation rewrote, which the
  recorder keeps next to an exchange's own bodies in `rewritten_bodies`
  (`HttpExchangeRecorder.store_rewritten_bodies/3`).

  An exchange's `request_*` / `response_*` body columns hold the bodies as
  the client and the upstream sent them; these are what the rules turned
  them into, decoded. Displaying one is subject to the same masking as the
  originals: callers run the result through it.

  `store/4` writes them, for the recorder.
  """

  require Logger

  alias ReactiveProxy.BodyStorage
  alias ReactiveProxy.DataRedactor
  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Settings.Defaults

  @doc """
  Stores the rewritten bodies of one exchange (`%{side => %{body:,
  content_type:}}`, `BodyRewrite.put_rewritten/4`) for the recorder:
  `%{"request" | "response" => entry}`. A small text body is kept inline;
  anything else is a file in the exchange's own date directory
  (`BodyStorage.generate_file_path/4`, id `"<record_id>-rewritten-<side>"`),
  which partition retention deletes with the originals. Body redaction
  applies as to the originals.

  A body held in a file (`Pipelines.Body`, a spool the codec handed over)
  is renamed into place: same storage directory, no copy. Under body
  redaction it is read, redacted and written instead, unless it is larger
  than `Defaults.max_decompressed_body_bytes/0`, which is renamed
  unredacted as an original body that size is stored. One that cannot be
  renamed is logged and stored as `capture_failed`.
  """
  @spec store(map(), String.t(), String.t() | nil, String.t() | nil) :: map()
  def store(bodies, record_id, tenant_id, url) do
    Map.new(bodies, fn {side, %{body: body, content_type: content_type}} ->
      file_id = "#{record_id}-rewritten-#{side}"
      {to_string(side), store_body(body, content_type, file_id, tenant_id, url || "")}
    end)
  end

  defp store_body({:inline, body}, content_type, file_id, tenant_id, url),
    do: store_body(body, content_type, file_id, tenant_id, url)

  defp store_body({:file, path, size} = held, content_type, file_id, tenant_id, url) do
    if DataRedactor.redaction_enabled?(tenant_id) and
         size <= Defaults.max_decompressed_body_bytes() do
      case File.read(path) do
        {:ok, body} ->
          Body.release(held)
          store_body(body, content_type, file_id, tenant_id, url)

        {:error, reason} ->
          Logger.error("Failed to read a rewritten body at #{path}: #{inspect(reason)}")
          %{"size" => size, "content_type" => content_type, "storage_type" => "capture_failed"}
      end
    else
      rename(held, content_type, file_id, tenant_id, url)
    end
  end

  defp store_body(body, content_type, file_id, tenant_id, url) when is_binary(body) do
    body = DataRedactor.redact_body(body, tenant_id)
    base = %{"size" => byte_size(body), "content_type" => content_type}

    if byte_size(body) <= BodyStorage.inline_threshold() and String.valid?(body) do
      Map.merge(base, %{"storage_type" => "inline_text", "text" => body})
    else
      path = BodyStorage.generate_file_path(file_id, tenant_id, url, content_type || "")

      case File.write(path, body) do
        :ok ->
          Map.merge(base, %{"storage_type" => "file", "file_path" => path})

        {:error, reason} ->
          Logger.error("Failed to store a rewritten body at #{path}: #{inspect(reason)}")
          Map.put(base, "storage_type", "capture_failed")
      end
    end
  end

  defp rename({:file, source, size} = held, content_type, file_id, tenant_id, url) do
    base = %{"size" => size, "content_type" => content_type}
    target = BodyStorage.generate_file_path(file_id, tenant_id, url, content_type || "")

    case File.rename(source, target) do
      :ok ->
        Map.merge(base, %{"storage_type" => "file", "file_path" => target})

      {:error, reason} ->
        Logger.error(
          "Failed to move a rewritten body from #{source} to #{target}: #{inspect(reason)}"
        )

        Body.release(held)
        Map.put(base, "storage_type", "capture_failed")
    end
  end

  @type side :: :request | :response

  @doc "Whether the exchange has a rewritten body on `side`."
  @spec rewritten?(map(), side()) :: boolean()
  def rewritten?(exchange, side), do: entry(exchange, side) != nil

  @doc """
  The rewritten body on `side`: `{:ok, body, content_type}`, `:none` when the
  rules left that side alone, or `{:error, reason}` when it was rewritten but
  cannot be read (it could not be stored, or its file is gone).
  """
  @spec read(map(), side()) :: {:ok, binary(), String.t() | nil} | :none | {:error, term()}
  def read(exchange, side) do
    case entry(exchange, side) do
      nil -> :none
      entry -> read_entry(entry, exchange)
    end
  end

  @doc "The stored size of the rewritten body on `side`, or nil."
  @spec size(map(), side()) :: non_neg_integer() | nil
  def size(exchange, side) do
    case entry(exchange, side) do
      %{"size" => size} -> size
      _ -> nil
    end
  end

  defp entry(exchange, side) do
    case Map.get(exchange, :rewritten_bodies) || Map.get(exchange, "rewritten_bodies") do
      %{} = bodies -> Map.get(bodies, to_string(side))
      _ -> nil
    end
  end

  defp read_entry(%{"storage_type" => "inline_text", "text" => text} = entry, _exchange),
    do: {:ok, text, entry["content_type"]}

  defp read_entry(%{"storage_type" => "file", "file_path" => path} = entry, exchange) do
    # SECURITY: the path comes from a database row; read only inside this
    # exchange's tenant storage.
    if BodyStorage.within_tenant_storage?(path, tenant_id(exchange)) do
      case File.read(path) do
        {:ok, body} ->
          {:ok, body, entry["content_type"]}

        {:error, reason} ->
          Logger.warning("Rewritten body file #{path} cannot be read: #{inspect(reason)}")
          {:error, reason}
      end
    else
      Logger.error("Rewritten body path outside the tenant's storage refused: #{path}")
      {:error, :outside_storage}
    end
  end

  defp read_entry(%{"storage_type" => "capture_failed"}, _exchange), do: {:error, :capture_failed}
  defp read_entry(_entry, _exchange), do: {:error, :unreadable}

  defp tenant_id(exchange), do: Map.get(exchange, :tenant_id) || Map.get(exchange, "tenant_id")
end
