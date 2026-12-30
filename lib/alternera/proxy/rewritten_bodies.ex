defmodule Alternera.Proxy.RewrittenBodies do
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

  alias Alternera.BinarySlice
  alias Alternera.BodyStorage
  alias Alternera.DataRedactor
  alias Alternera.Plugin.Body
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.StorageUsage

  @doc """
  Stores the rewritten bodies of one exchange (`%{side => %{body:,
  content_type:}}`, `BodyRewrite.put_rewritten/4`) for the recorder:
  `%{"request" | "response" => entry}`, under the rules an exchange's own
  bodies are stored by (`BodyStorage.store_body/10`). Body redaction applies
  as to the originals.

  * A body larger than the tenant's `body_max_size_bytes` (0 is no limit)
    keeps its start, as below, with `"reason" => "over_size_limit"`, whatever
    its host: the original over the limit keeps its start too. An entry
    whose `size` is over its body's holds only the start already (a
    streamed body's as-sent spool, cut at that limit as it was written):
    it is stored the same way, with that whole size.
  * A body over the inline threshold that the tenant's limit on body files
    or the disk has no room for (`StorageUsage.room/2`) keeps its start,
    with `"reason" => "storage_full"`.
  * A body within the inline threshold is kept whole: inline when it is
    text, otherwise as a file (base64-encoded inline when there is no room
    for one).
  * A larger body for a host on the tenant's
    `save_large_payload_to_file_domains` is a file in the exchange's own
    date directory (`BodyStorage.generate_file_path/4`, id
    `"<record_id>-rewritten-<side>"`), which partition retention deletes
    with the originals.
  * A larger body for any other host keeps its first `inline_threshold/0`
    bytes, redacted, with `"truncated" => true` and the whole body's
    `"size"`: text cut on a whole UTF-8 character (`inline_text`), anything
    else base64-encoded (`inline_binary`, `"base64"`).

  A body held in a file (`Plugin.Body`, a spool the codec handed over)
  that is kept as a file is renamed into place: same storage directory, no
  copy. Under body redaction it is read, redacted and written instead; one
  larger than `Defaults.max_decompressed_body_bytes/0` is never read whole:
  it is renamed into place and redacted there (`DataRedactor.StagedFile`),
  as the recorder does for an original past that size. One the redactor
  cannot finish is not kept (`capture_failed`). An entry stored with
  `"reason" => "too_large_to_redact"` (a truncated start, before
  2026-12-01), or as `"not_kept"` with either reason (before 2026-10-15),
  still reads as it did. Only the prefix
  of a held file that is truncated is read. A held file that is not renamed
  is released. One that cannot be renamed or read is logged and stored as
  `capture_failed`.

  `opts`, both from the exchange's matched Configuration steps:

  * `:redaction` — the exchange's `DataRedactor` scope, whose request or
    response patterns apply to that side's body (the tenant's settings
    alone when absent);
  * `:large_body_recording` — `:spill_to_file` or `:truncate`, deciding
    ahead of the tenant's file-storage list
    (`BodyStorage.recording_strategy_for/3`).
  """
  @spec store(map(), String.t(), String.t() | nil, String.t() | nil, keyword()) :: map()
  def store(bodies, record_id, tenant_id, url, opts \\ []) do
    url = url || ""

    to_file? =
      BodyStorage.recording_strategy_for(url, tenant_id, %{
        directives: overflow_directive(Keyword.get(opts, :large_body_recording))
      }) == :spill_to_file

    scope = DataRedactor.scope(Keyword.get(opts, :redaction) || tenant_id)

    Map.new(bodies, fn {side, %{body: body, content_type: content_type} = entry} ->
      file_id = "#{record_id}-rewritten-#{side}"

      where = %{
        file_id: file_id,
        tenant_id: tenant_id,
        url: url,
        to_file?: to_file?,
        scope: scope,
        side: body_side(side)
      }

      {to_string(side), store_body(Body.wrap(body), content_type, where, Map.get(entry, :size))}
    end)
  end

  defp store_body(held, content_type, where, whole_size) do
    size = max(Body.size(held), whole_size || 0)
    limit = max_body_size(where.tenant_id)

    cond do
      (limit > 0 and size > limit) or size > Body.size(held) ->
        Logger.warning(
          "A rewritten body of #{size} bytes is over the #{limit}-byte recording limit; " <>
            "keeping its start"
        )

        held
        |> store_prefix(size, content_type, where)
        |> with_reason("over_size_limit")

      size > BodyStorage.inline_threshold() ->
        store_large(held, size, content_type, where)

      true ->
        keep(held, size, content_type, where)
    end
  end

  # Over the inline threshold: a file, for a listed host with room for it.
  defp store_large(held, size, content_type, where) do
    cond do
      not where.to_file? ->
        store_prefix(held, size, content_type, where)

      StorageUsage.room(where.tenant_id, size) != :ok ->
        held
        |> store_prefix(size, content_type, where)
        |> with_reason("storage_full")

      true ->
        keep(held, size, content_type, where)
    end
  end

  # A small body is kept whole in the row when there is no room for a file.
  defp keep(held, size, content_type, where) do
    no_file? =
      size <= BodyStorage.inline_threshold() and StorageUsage.room(where.tenant_id, size) != :ok

    where = Map.put(where, :no_file?, no_file?)

    if Body.file?(held),
      do: store_file(held, size, content_type, where),
      else: store_whole(Body.read(held), content_type, where)
  end

  # A held file kept whole: renamed into place, or read and redacted under
  # body redaction when it fits in memory, or else renamed and redacted in
  # its file.
  defp store_file(held, size, content_type, where) do
    cond do
      not where.no_file? and not DataRedactor.Scope.active?(where.scope, where.side) ->
        rename(held, content_type, where)

      size > Defaults.max_decompressed_body_bytes() ->
        held
        |> rename(content_type, where)
        |> redact_in_file(where)

      true ->
        case read_held(held) do
          {:ok, body} -> store_whole(body, content_type, where)
          :error -> capture_failed(size, content_type)
        end
    end
  end

  # The body cut to the inline threshold, as an original from a host off the
  # file-storage list is. Redaction runs over a window past the cut so that
  # a match the cut would split is redacted whole before it is cut. A match
  # longer than the window's tail (another `threshold` bytes) that starts
  # before the cut is not matched in the window and its start is kept as
  # read; an original is cut before it is redacted, so it shares the edge
  # with any match the cut splits.
  defp store_prefix(held, size, content_type, where) do
    threshold = BodyStorage.inline_threshold()

    case read_prefix(held, threshold * 2) do
      {:ok, window} ->
        Body.release(held)

        window
        |> DataRedactor.redact_body(where.scope, where.side)
        |> prefix_entry(threshold, size, content_type)

      :error ->
        capture_failed(size, content_type)
    end
  end

  # Why only the start was kept, when it is not the host's place on the
  # file-storage list (`truncation_reason/2`).
  defp with_reason(%{"truncated" => true} = entry, reason), do: Map.put(entry, "reason", reason)
  defp with_reason(entry, _reason), do: entry

  defp prefix_entry(window, threshold, size, content_type) do
    base = %{"size" => size, "content_type" => content_type, "truncated" => true}
    text = cut_text(window, threshold)

    if String.valid?(text) and not BodyStorage.is_binary_content?(text, content_type) do
      Map.merge(base, %{"storage_type" => "inline_text", "text" => text})
    else
      bytes = BinarySlice.truncate(window, threshold)
      Map.merge(base, %{"storage_type" => "inline_binary", "base64" => Base.encode64(bytes)})
    end
  end

  # `window` cut at `max` bytes on a whole UTF-8 character.
  defp cut_text(window, max) when byte_size(window) <= max, do: window

  defp cut_text(window, max) do
    length =
      Enum.find([max, max - 1, max - 2], max - 3, fn at ->
        Bitwise.band(:binary.at(window, at), 0xC0) != 0x80
      end)

    :binary.copy(binary_part(window, 0, length))
  end

  defp store_whole(body, content_type, where) do
    body = DataRedactor.redact_body(body, where.scope, where.side)
    base = %{"size" => byte_size(body), "content_type" => content_type}

    cond do
      byte_size(body) <= BodyStorage.inline_threshold() and String.valid?(body) ->
        Map.merge(base, %{"storage_type" => "inline_text", "text" => body})

      where.no_file? ->
        Map.merge(base, %{"storage_type" => "inline_binary", "base64" => Base.encode64(body)})

      true ->
        write_whole(body, base, content_type, where)
    end
  end

  defp write_whole(body, base, content_type, where) do
    path =
      BodyStorage.generate_file_path(
        where.file_id,
        where.tenant_id,
        where.url,
        content_type || ""
      )

    case File.write(path, body) do
      :ok ->
        StorageUsage.add(where.tenant_id, byte_size(body))
        Map.merge(base, %{"storage_type" => "file", "file_path" => path})

      {:error, reason} ->
        Logger.error("Failed to store a rewritten body at #{path}: #{inspect(reason)}")
        Map.put(base, "storage_type", "capture_failed")
    end
  end

  defp rename({:file, source, size} = held, content_type, where) do
    base = %{"size" => size, "content_type" => content_type}

    target =
      BodyStorage.generate_file_path(
        where.file_id,
        where.tenant_id,
        where.url,
        content_type || ""
      )

    case File.rename(source, target) do
      :ok ->
        StorageUsage.add(where.tenant_id, size)
        Map.merge(base, %{"storage_type" => "file", "file_path" => target})

      {:error, reason} ->
        Logger.error(
          "Failed to move a rewritten body from #{source} to #{target}: #{inspect(reason)}"
        )

        Body.release(held)
        Map.put(base, "storage_type", "capture_failed")
    end
  end

  # The renamed file redacted in place, never read whole. A file the
  # redactor gives up is gone (`StagedFile.redact/2`), so the entry says the
  # body could not be stored.
  defp redact_in_file(%{"storage_type" => "file", "file_path" => path} = entry, where) do
    patterns = DataRedactor.Scope.body_patterns(where.scope, where.side)

    case DataRedactor.StagedFile.redact(path, patterns) do
      {:ok, size} ->
        %{entry | "size" => size}

      {:error, reason} ->
        Logger.error(
          "Failed to redact a rewritten body at #{path}: #{inspect(reason)}; not keeping it"
        )

        entry
        |> Map.delete("file_path")
        |> Map.put("storage_type", "capture_failed")
    end
  end

  defp redact_in_file(entry, _where), do: entry

  defp read_held({:file, path, _size} = held) do
    case File.read(path) do
      {:ok, body} ->
        Body.release(held)
        {:ok, body}

      {:error, reason} ->
        Logger.error("Failed to read a rewritten body at #{path}: #{inspect(reason)}")
        Body.release(held)
        :error
    end
  end

  defp read_prefix({:inline, body}, max),
    do: {:ok, binary_part(body, 0, min(byte_size(body), max))}

  defp read_prefix({:file, path, _size} = held, max) do
    {:ok, Body.read_prefix(held, max)}
  rescue
    error in File.Error ->
      Logger.error("Failed to read a rewritten body at #{path}: #{Exception.message(error)}")
      Body.release(held)
      :error
  end

  defp capture_failed(size, content_type),
    do: %{"storage_type" => "capture_failed", "size" => size, "content_type" => content_type}

  defp max_body_size(tenant_id),
    do: Settings.get_storage_setting(tenant_id, :body_max_size_bytes)

  # Which body patterns of the scope apply. A scope with none for the side
  # leaves body bytes alone (as `Streaming.Recording` decides for the
  # originals).
  defp overflow_directive(nil), do: %{}
  defp overflow_directive(strategy), do: %{large_body_recording: strategy}

  defp body_side(side) when side in [:request, "request"], do: :request
  defp body_side(side) when side in [:response, "response"], do: :response

  @type side :: :request | :response

  @doc "Whether the exchange has a rewritten body on `side`."
  @spec rewritten?(map(), side()) :: boolean()
  def rewritten?(exchange, side), do: entry(exchange, side) != nil

  @doc """
  The rewritten body on `side`, whole: `{:ok, body, content_type}`, `:none`
  when the rules left that side alone, or `{:error, reason}` when it was
  rewritten but cannot be read whole: it was kept only in part
  (`:truncated`), not kept (`:too_large_to_redact`, `:over_size_limit`),
  could not be stored, or its file is gone. Working on a prefix would give
  a result the whole body would not.
  """
  @spec read(map(), side()) :: {:ok, binary(), String.t() | nil} | :none | {:error, term()}
  def read(exchange, side) do
    case read_shown(exchange, side) do
      {:ok, _body, _content_type, true} -> {:error, :truncated}
      {:ok, body, content_type, false} -> {:ok, body, content_type}
      other -> other
    end
  end

  @doc """
  The rewritten body on `side` for display: as `read/2`, but a body kept
  only in part is `{:ok, prefix, content_type, true}` (its whole size is
  `size/2`), and a whole one `{:ok, body, content_type, false}`.
  """
  @spec read_shown(map(), side()) ::
          {:ok, binary(), String.t() | nil, boolean()} | :none | {:error, term()}
  def read_shown(exchange, side) do
    case entry(exchange, side) do
      nil ->
        :none

      entry ->
        case read_entry(entry, exchange) do
          {:ok, body} -> {:ok, body, entry["content_type"], entry["truncated"] == true}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc "Why the rewritten body cannot be read, as a clause about it (`read/2`'s reasons)."
  @spec error_text(term()) :: String.t()
  def error_text(:capture_failed), do: "it could not be stored when the exchange was recorded"
  def error_text(:enoent), do: "its file is gone"
  def error_text(:outside_storage), do: "its file is outside the tenant's storage"

  def error_text(:truncated), do: "only its start was kept"

  def error_text(:too_large_to_redact),
    do: "it was not kept: it is too large for body redaction"

  def error_text(:over_size_limit), do: "it was not kept: it is over the recording size limit"

  def error_text(reason) when is_atom(reason),
    do: reason |> Atom.to_string() |> String.replace("_", " ")

  def error_text(reason), do: inspect(reason)

  @doc """
  Why only the start of the rewritten body on `side` was kept, as a clause
  about the body: it is over the recording size limit, too large to redact,
  or (no reason stored) its host is not on the tenant's large-payload file
  storage list. Nil when the body was kept whole or not rewritten.
  """
  @spec truncation_text(map(), side()) :: String.t() | nil
  def truncation_text(exchange, side) do
    case entry(exchange, side) do
      %{"truncated" => true, "reason" => "over_size_limit"} ->
        "it is over the recording size limit"

      %{"truncated" => true, "reason" => "too_large_to_redact"} ->
        "it is too large for body redaction"

      %{"truncated" => true, "reason" => "storage_full"} ->
        "the tenant's limit on stored body files, or the disk's, is reached"

      %{"truncated" => true} ->
        "its host is not on the tenant's large-payload file storage list"

      _whole ->
        nil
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

  defp read_entry(%{"storage_type" => "inline_text", "text" => text}, _exchange)
       when is_binary(text),
       do: {:ok, text}

  defp read_entry(%{"storage_type" => "inline_binary", "base64" => data}, _exchange) do
    case Base.decode64(data) do
      {:ok, body} ->
        {:ok, body}

      :error ->
        Logger.warning("A rewritten body's inline bytes are not valid base64")
        {:error, :unreadable}
    end
  end

  defp read_entry(%{"storage_type" => "file", "file_path" => path}, exchange) do
    # SECURITY: the path comes from a database row; read only inside this
    # exchange's tenant storage.
    if BodyStorage.within_tenant_storage?(path, tenant_id(exchange)) do
      case File.read(path) do
        {:ok, body} ->
          {:ok, body}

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

  defp read_entry(%{"storage_type" => "not_kept", "reason" => "too_large_to_redact"}, _exchange),
    do: {:error, :too_large_to_redact}

  defp read_entry(%{"storage_type" => "not_kept", "reason" => "over_size_limit"}, _exchange),
    do: {:error, :over_size_limit}

  defp read_entry(_entry, _exchange), do: {:error, :unreadable}

  defp tenant_id(exchange), do: Map.get(exchange, :tenant_id) || Map.get(exchange, "tenant_id")
end
