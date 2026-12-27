defmodule Alternera.Pipelines.ExchangeSnapshot do
  @moduledoc """
  Builds snapshots of HTTP exchange data for test autocomplete.

  Snapshots capture the essential data needed for test editor autocomplete:
  - Request/response headers
  - Request/response bodies (truncated to 64KB)
  - Query parameters
  - Status code and timing

  Snapshots are stored on Test records and survive exchange deletion.

  `build_for_pipeline/1` builds the copy a pipeline keeps of its linked
  exchange (`pipelines.linked_exchange_snapshot`): the same fields plus
  what the pipeline editor's preview reads (`Pipelines.Preview`,
  `Proxy.RecordedBody`), and `as_exchange/1` turns it back into an
  exchange-shaped map the preview, `Pipelines.JsonPaths` and
  `PipelinesLive.NameHints` take. The migration that added the column
  built the same map in SQL, once, for the pipelines linked before it
  (`AddPipelineLinkedExchangeSnapshot.snapshot_select_sql/0`).

  A body over 64 KB is cut at the last whole UTF-8 character at or before
  64 KB, so the cut text stays valid UTF-8 (a jsonb string must be).
  """

  require Logger

  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Provisional.SavedOutput
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HttpExchange

  # 64KB
  @max_body_size 64 * 1024

  @doc """
  Builds a snapshot map from an HTTP exchange.

  Bodies larger than 64KB are truncated with "[truncated]" suffix.
  All timestamps are converted to ISO8601 strings.

  ## Examples

      iex> ExchangeSnapshot.build_snapshot(exchange)
      %{
        "method" => "POST",
        "url" => "https://api.example.com/users",
        "request_headers" => %{"content-type" => "application/json"},
        ...
      }
  """
  @spec build_snapshot(HttpExchange.t() | map()) :: map()
  def build_snapshot(%HttpExchange{} = exchange) do
    build_snapshot_from(exchange)
  end

  # In-memory exchange view (same shape as the Ash row, built by
  # `HttpExchangeRecorder.build_and_record_async/4`) — handed in by
  # the streaming auto-mock path so we can avoid a DB roundtrip.
  def build_snapshot(exchange) when is_map(exchange) do
    build_snapshot_from(exchange)
  end

  defp build_snapshot_from(exchange, cut \\ &truncate_body/1) do
    %{
      "method" => fetch(exchange, :method),
      "url" => fetch(exchange, :url),
      "request_headers" => fetch(exchange, :request_headers) || %{},
      "response_headers" => fetch(exchange, :response_headers) || %{},
      "query_params" => fetch(exchange, :query_params) || %{},
      "request_text_body" => cut.(fetch(exchange, :request_text_body)),
      "response_text_body" => cut.(fetch(exchange, :response_text_body)),
      "status_code" => fetch(exchange, :status_code),
      "response_time_us" => fetch(exchange, :response_time_us),
      "client_ip" => fetch(exchange, :client_ip),
      "client_id" => fetch(exchange, :client_id),
      "requested_at" => format_datetime(fetch(exchange, :requested_at))
    }
  end

  @doc """
  The copy a pipeline keeps of its linked exchange: `build_snapshot/1`'s
  fields, with each body cut but not marked (no `"[truncated]"` suffix),
  plus:

    * `"exchange_id"`;
    * per side, `content_type`, `body_size`, `body_decompressed`, and
      `is_truncated` (true when the recording kept only part of the body,
      or when the copy cut it), so the preview reports such a body as
      skipped rather than previewing a prefix;
    * per side, `storage_type`: `"inline_text"` for a text body the copy
      holds, `"capture_failed"` as recorded, `"not_copied"` for a body
      stored as binary or in a file (the copy keeps text only), nil
      without a body;
    * `original_request` and `original_response` as recorded;
    * `draft`, what the exchange ran instead of Live, if anything
      (`Proxy.DraftCall.recorded/1`);
    * `rewritten_bodies`, per side: an inline text entry with its text cut
      the same way (`"truncated"` says whether it was), any other entry as
      `"not_copied"` (or `"capture_failed"`) with its size and content
      type; nil without one.

  Values are copied as recorded, so already redacted; masking is applied
  where the copy is shown, as for the exchange itself.
  """
  @spec build_for_pipeline(HttpExchange.t() | map()) :: map()
  def build_for_pipeline(exchange) when is_map(exchange) do
    request_text = fetch(exchange, :request_text_body)
    response_text = fetch(exchange, :response_text_body)

    exchange
    |> build_snapshot_from(&cut_body/1)
    |> Map.merge(%{
      "exchange_id" => to_string_or_nil(fetch(exchange, :id)),
      "requested_at" => format_datetime_usec(fetch(exchange, :requested_at)),
      "request_content_type" => fetch(exchange, :request_content_type),
      "response_content_type" => fetch(exchange, :response_content_type),
      "request_body_size" => fetch(exchange, :request_body_size),
      "response_body_size" => fetch(exchange, :response_body_size),
      "request_body_decompressed" => fetch(exchange, :request_body_decompressed),
      "response_body_decompressed" => fetch(exchange, :response_body_decompressed),
      "request_is_truncated" => truncated?(exchange, :request_is_truncated, request_text),
      "response_is_truncated" => truncated?(exchange, :response_is_truncated, response_text),
      "request_storage_type" => copy_storage_type(exchange, :request),
      "response_storage_type" => copy_storage_type(exchange, :response),
      "original_request" => fetch(exchange, :original_request),
      "original_response" => fetch(exchange, :original_response),
      "draft" => draft_fact(exchange),
      "rewritten_bodies" => copy_rewritten_bodies(fetch(exchange, :rewritten_bodies))
    })
  end

  defp draft_fact(exchange) do
    with %{} = fact <- ExchangeMetadata.get(fetch(exchange, :metadata), :draft),
         do: Map.new(fact, fn {key, value} -> {Atom.to_string(key), value} end)
  end

  # The fields `as_exchange/1` gives back, as the exchange's atom keys.
  @exchange_fields ~w(method url request_headers response_headers query_params
    request_text_body response_text_body status_code response_time_us client_ip
    client_id request_content_type response_content_type request_body_size
    response_body_size request_body_decompressed response_body_decompressed
    request_is_truncated response_is_truncated request_storage_type
    response_storage_type original_request original_response rewritten_bodies)a

  @doc """
  An exchange-shaped map (atom keys, as an `HttpExchange` has them) from a
  `build_for_pipeline/1` copy, with `:id` the exchange's id, `:tenant_id`
  the given tenant's and `:requested_at` a `DateTime`. Storage types stay
  strings; `Proxy.RecordedBody` reads them as such.
  """
  @spec as_exchange(map(), String.t() | nil) :: map()
  def as_exchange(snapshot, tenant_id) when is_map(snapshot) do
    @exchange_fields
    |> Map.new(fn field -> {field, Map.get(snapshot, Atom.to_string(field))} end)
    |> Map.merge(%{
      id: snapshot["exchange_id"],
      tenant_id: tenant_id,
      metadata: %{"draft" => snapshot["draft"]},
      requested_at: parse_datetime(snapshot["requested_at"])
    })
  end

  # What a copy keeps of an execution: the row, without its tenant.
  @execution_fields ~w(id pipeline_id pipeline_revision exchange_id request_id method
    original_url transformed_url conditions_matched summary execution_time_us reductions
    success error_message)a

  # What a copy's recording holds, raised when it comes to hold more:
  # 2 reads the calls a Script's `pipeline.call` made and keeps one output
  # per call of a step that called more than once.
  @recording_version 2

  @doc """
  `copy` (`build_for_pipeline/1`) with the recording a preview reads off
  the exchange: `"executions"`, every pipeline's on it as `as_executions/1`
  gives them back, `"recorded_outputs"`, the outputs of the calls its
  steps made (`ApiActions.recorded_outputs/4`), and `"recording_version"`,
  what `current_recording?/1` checks.
  """
  @spec put_recording(map(), [map()], map()) :: map()
  def put_recording(copy, executions, recorded_outputs) do
    Map.merge(copy, %{
      "executions" => Enum.map(executions, &copy_execution/1),
      "recorded_outputs" => recorded_outputs,
      "recording_version" => @recording_version
    })
  end

  @doc """
  The version of the recording `put_recording/3` writes today.
  """
  @spec recording_version() :: pos_integer()
  def recording_version, do: @recording_version

  @doc """
  Whether `copy` holds the recording as `put_recording/3` writes it today;
  one taken before misses some outputs (`Pipelines.ExchangeCopyRefresh`
  takes it again while the exchange is stored).
  """
  @spec current_recording?(map() | nil) :: boolean()
  def current_recording?(%{"recording_version" => version}) when is_integer(version),
    do: version >= @recording_version

  def current_recording?(_copy), do: false

  defp copy_execution(execution) do
    pipeline = Map.get(execution, :pipeline)

    @execution_fields
    |> Map.new(fn field -> {Atom.to_string(field), Map.get(execution, field)} end)
    |> Map.merge(%{
      "inserted_at" => format_datetime_usec(Map.get(execution, :inserted_at)),
      "pipeline_name" => pipeline_field(pipeline, :name),
      "pipeline_priority" => pipeline_field(pipeline, :priority)
    })
  end

  defp pipeline_field(%{} = pipeline, field), do: Map.get(pipeline, field)
  defp pipeline_field(_gone, _field), do: nil

  @doc """
  The executions of a copy (`put_recording/3`) as read from the store, in
  the order they ran, each with its pipeline's recorded name and priority
  under `:pipeline`, with no id: only the name of a pipeline deleted since
  survives (`ExchangeExecutions.from_copy/3` puts the stored ones on). `[]`
  for a copy taken before copies held them.
  """
  @spec as_executions(map() | nil) :: [struct()]
  def as_executions(%{"executions" => executions}) when is_list(executions) do
    Enum.map(executions, fn copied ->
      fields = Map.new(@execution_fields, &{&1, Map.get(copied, Atom.to_string(&1))})

      PipelineExecution
      |> struct(fields)
      |> Map.merge(%{
        inserted_at: parse_datetime(copied["inserted_at"]),
        pipeline: %{
          id: nil,
          name: copied["pipeline_name"],
          priority: copied["pipeline_priority"]
        }
      })
    end)
  end

  def as_executions(_copy), do: []

  @doc """
  The call outputs of a copy (`put_recording/3`), as `Preview.run/3`'s
  `:recorded_outputs` takes them: without the steps of `pipeline` that have
  a saved output, which goes first.
  """
  @spec recorded_outputs(map() | nil, map()) :: map()
  def recorded_outputs(%{"recorded_outputs" => %{} = outputs}, pipeline) do
    saved = Map.keys(Map.get(pipeline, :step_outputs) || %{})

    case Map.get(pipeline, :id) do
      id when is_map_key(outputs, id) -> Map.update!(outputs, id, &Map.drop(&1, saved))
      _other -> outputs
    end
  end

  def recorded_outputs(_copy, _pipeline), do: %{}

  defp truncated?(exchange, field, text),
    do: fetch(exchange, field) == true or (is_binary(text) and byte_size(text) > @max_body_size)

  # Each side's fields by name, so no field name is built at run time.
  @side_fields %{
    request:
      {:request_storage_type, :request_text_body, :request_binary_body, :request_body_file_path},
    response:
      {:response_storage_type, :response_text_body, :response_binary_body,
       :response_body_file_path}
  }

  defp copy_storage_type(exchange, side) do
    {storage_type, text_body, binary_body, body_file_path} = Map.fetch!(@side_fields, side)
    storage = exchange |> fetch(storage_type) |> to_string_or_nil()

    cond do
      storage == "capture_failed" ->
        "capture_failed"

      is_binary(fetch(exchange, text_body)) ->
        "inline_text"

      storage in ["file", "inline_binary"] or
        is_binary(fetch(exchange, binary_body)) or
          is_binary(fetch(exchange, body_file_path)) ->
        "not_copied"

      true ->
        nil
    end
  end

  defp copy_rewritten_bodies(bodies) when is_map(bodies) and map_size(bodies) > 0 do
    Map.new(bodies, fn {side, entry} -> {to_string(side), copy_rewritten_entry(entry)} end)
  end

  defp copy_rewritten_bodies(_none), do: nil

  defp copy_rewritten_entry(%{"storage_type" => "inline_text"} = entry) do
    text = entry["text"]

    %{
      "storage_type" => "inline_text",
      "text" => cut_body(text),
      "size" => entry["size"],
      "content_type" => entry["content_type"],
      "truncated" =>
        entry["truncated"] == true or (is_binary(text) and byte_size(text) > @max_body_size)
    }
  end

  defp copy_rewritten_entry(%{"storage_type" => "not_kept"} = entry),
    do: Map.take(entry, ["storage_type", "reason", "size", "content_type"])

  defp copy_rewritten_entry(entry) when is_map(entry) do
    storage =
      if entry["storage_type"] == "capture_failed", do: "capture_failed", else: "not_copied"

    %{"storage_type" => storage, "size" => entry["size"], "content_type" => entry["content_type"]}
  end

  defp copy_rewritten_entry(_entry),
    do: %{"storage_type" => "not_copied", "size" => nil, "content_type" => nil}

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(value), do: to_string(value)

  defp fetch(%HttpExchange{} = exchange, key), do: Map.get(exchange, key)
  defp fetch(exchange, key) when is_map(exchange), do: Map.get(exchange, key)

  @doc """
  Returns an empty exchange data structure.
  """
  @spec empty_exchange_data() :: map()
  def empty_exchange_data do
    %{
      method: nil,
      url: nil,
      request_headers: %{},
      response_headers: %{},
      query_params: %{},
      request_text_body: nil,
      response_text_body: nil,
      status_code: nil,
      response_time_us: nil,
      client_ip: nil,
      client_id: nil,
      requested_at: nil
    }
  end

  # Private helpers

  defp truncate_body(nil), do: nil

  defp truncate_body(body) when is_binary(body) do
    if byte_size(body) > @max_body_size do
      cut_body(body) <> "[truncated]"
    else
      body
    end
  end

  # At most 64 KB, ending on a whole UTF-8 character: when the byte after
  # the cut continues a character (10xxxxxx), the cut moves back to where
  # that character starts, at most three bytes. The migration's SQL makes
  # the same cut.
  @doc "The most a copy keeps of a body, in bytes."
  @spec max_body_size() :: pos_integer()
  def max_body_size, do: @max_body_size

  @doc """
  `body` cut at `max_body_size/0` bytes on a whole UTF-8 character, unmarked;
  nil for nil.
  """
  @spec cut_body(binary() | Body.t() | nil) :: binary() | nil
  def cut_body(nil), do: nil
  def cut_body({:inline, body}), do: cut_body(body)

  # A spooled body: read only what the cut can keep, and the byte after it
  # that says whether the cut ends inside a character.
  def cut_body({:file, _path, _size} = body),
    do: body |> Body.read_prefix(@max_body_size + 1) |> cut_body()

  def cut_body(body) when is_binary(body), do: SavedOutput.cut(body, @max_body_size)

  defp format_datetime(nil), do: nil

  defp format_datetime(%DateTime{} = dt) do
    DateTime.to_iso8601(dt)
  end

  defp format_datetime(%NaiveDateTime{} = ndt) do
    ndt
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  # Always six fractional digits, as the migration's SQL writes them.
  defp format_datetime_usec(nil), do: nil

  defp format_datetime_usec(%DateTime{microsecond: {us, _precision}} = dt),
    do: DateTime.to_iso8601(%{dt | microsecond: {us, 6}})

  defp format_datetime_usec(%NaiveDateTime{} = ndt),
    do: ndt |> DateTime.from_naive!("Etc/UTC") |> format_datetime_usec()

  defp format_datetime_usec(other) when is_binary(other), do: other

  defp parse_datetime(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _offset} ->
        dt

      {:error, reason} ->
        Logger.warning("Exchange copy: requested_at #{inspect(text)} unreadable: #{reason}")
        nil
    end
  end

  defp parse_datetime(_none), do: nil
end
