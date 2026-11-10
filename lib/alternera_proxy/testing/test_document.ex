defmodule AlterneraProxy.Testing.TestDocument do
  @moduledoc """
  A test (`AlterneraProxy.Testing.Test`) as an editing session holds it:
  a string-keyed map, and the operations that change it. Pure; the test
  counterpart of `Editing.Document`.

  ## Shape

    * the test's own fields (`fields/0`), each a value. Binary bodies are
      base64 text, atoms and datetimes their strings, `assertions` the
      whole tree. Fields the system maintains (`last_executed_at`,
      `update_available` and the like) are not in it, so a save never
      writes them.
    * `"conditions"`: a list, each condition with an editing id under
      `"_eid"` (`cond-<n>`) and, when it was read from a stored map, the
      key it was stored under in `"_key"`. Stored, as the editor stores
      them, as a map: each under its `"_key"`, a new one under the first
      free `"item_<n>"` of its place, so a save never renames the stored
      keys of conditions it did not add. `"_key"` is never sent in an
      operation and kept when a condition is replaced.
    * `"response_headers"`: a list of rows `%{"id", "name", "value",
      "enabled"}`, as the editor shows them (`rh-<n>`). Stored, as the
      editor's Save has always stored them, as a flat `name => value` map
      of the enabled rows with a name; a mock's reserved headers
      (`TestFromExchange.reserved_header?/1`) are dropped on reading, as
      the editor drops them.
    * `"request_headers"`, `"query_params"`: `name => value` maps; the
      name is the identity.
    * `"labels"`: `key => value`.
    * `"_seq"`: the counter editing ids are minted from.

  ## Operations

  A string-keyed map with a `"type"`:

      set_field        field, value
      add_condition    condition, index?      remove_condition id
      set_condition    id, field, value       replace_condition id, condition
      add_header       row, index?            remove_header id
      set_header       id, field (name|value|enabled), value
      set_entry        list (request_headers|query_params), name, value
      remove_entry     list, name             rename_entry list, from, to
      set_label        key, value             remove_label key

  A missing id or name is `:gone`; anything malformed is `{:invalid,
  message}`. The last write wins; nothing is held.
  """

  alias AlterneraProxy.Testing.TestFromExchange

  @type t :: %{String.t() => term()}
  @type op :: %{String.t() => term()}
  @type reason :: :gone | {:invalid, String.t()}

  @eid "_eid"
  @key "_key"
  @seq "_seq"
  @max_op_bytes 4 * 1024 * 1024

  @fields ~w(name description type enabled use_host_auth priority host_pattern
             response_delay_ms concurrency_limit queue_size queue_timeout_ms
             over_limit_status answer_over_pipeline status_code response_content_type
             response_content_encoding response_script target_url target_method timeout_ms
             cron_schedule schedule_enabled environment_id
             request_text_body request_binary_body request_body_file_path
             request_content_type request_body_size request_storage_type
             request_is_truncated
             response_text_body response_binary_body response_body_file_path
             response_body_size response_storage_type response_is_truncated
             response_time_us client_ip user_agent created_from_request_id
             similarity_config url_pattern_config ignored_diff_patterns
             source_exchange_snapshot source_exchange_snapshot_at assertions)

  @binary_fields ~w(request_binary_body response_binary_body)
  @entry_lists ~w(request_headers query_params)
  @header_fields ~w(name value enabled)

  @doc "The fields `set_field` may set."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc "The lists `set_entry`, `remove_entry` and `rename_entry` take."
  @spec entry_lists() :: [String.t()]
  def entry_lists, do: @entry_lists

  @doc "The largest operation `apply/2` takes, in bytes (a body travels in one)."
  @spec max_op_bytes() :: pos_integer()
  def max_op_bytes, do: @max_op_bytes

  # ── building and storing ────────────────────────────────────────────────

  @doc """
  The document of a test: a `Test` struct, or a map with atom or string
  keys (a new test's seed).
  """
  @spec from_stored(map()) :: t()
  def from_stored(test) when is_map(test) do
    fields = Map.new(@fields, fn field -> {field, field_value(field, read(test, field))} end)
    type = fields["type"]

    fields
    |> Map.put("conditions", condition_list(read(test, "conditions")))
    |> Map.put("response_headers", header_rows(read(test, "response_headers"), type))
    |> Map.put("request_headers", entries(read(test, "request_headers")))
    |> Map.put("query_params", entries(read(test, "query_params")))
    |> Map.put("labels", read(test, "labels") || %{})
    |> Map.put(@seq, 0)
    |> mint_missing()
  end

  @doc "A document for a test not saved yet, from its seed."
  @spec new(map()) :: t()
  def new(fields \\ %{}), do: from_stored(fields)

  @doc """
  The document as the `:create` and `:update` actions take it: atom keys,
  binary bodies decoded, editing ids and the counter stripped.
  """
  @spec to_stored(t()) :: map()
  def to_stored(doc) do
    @fields
    |> Map.new(fn field -> {String.to_existing_atom(field), stored_value(field, doc[field])} end)
    |> only_mock_answers_over_pipeline()
    |> Map.put(:conditions, stored_conditions(doc["conditions"] || []))
    |> Map.put(:response_headers, flat_headers(doc["response_headers"] || []))
    |> Map.put(:request_headers, doc["request_headers"] || %{})
    |> Map.put(:query_params, doc["query_params"] || %{})
    |> Map.put(:labels, doc["labels"] || %{})
  end

  # Only a mock may answer over a pipeline (the resource refuses true on any
  # other type), so a mock turned into a spy or probe stores the switch off
  # rather than a stale true the save would then refuse.
  defp only_mock_answers_over_pipeline(%{answer_over_pipeline: true, type: type} = stored)
       when type not in ["mock", :mock],
       do: Map.put(stored, :answer_over_pipeline, false)

  defp only_mock_answers_over_pipeline(stored), do: stored

  @doc """
  The stored fields `doc` changes against `base`, as `to_stored/1` gives
  them: what a save writes, so a field the system changed meanwhile and
  the draft did not is left as it is.
  """
  @spec changed_fields(t(), t()) :: map()
  def changed_fields(doc, base) do
    stored = to_stored(doc)
    before = to_stored(base)
    Map.filter(stored, fn {field, value} -> Map.get(before, field) != value end)
  end

  @doc "Every editing id: conditions' and response header rows'."
  @spec addresses(t()) :: MapSet.t()
  def addresses(doc) do
    (Enum.map(doc["conditions"] || [], & &1[@eid]) ++
       Enum.map(doc["response_headers"] || [], & &1["id"]))
    |> MapSet.new()
  end

  # ── applying ────────────────────────────────────────────────────────────

  @doc """
  Applies `op`. Returns the new document and the operation as applied
  (minted ids filled in), or the reason it was refused.
  """
  @spec apply(t(), op()) :: {:ok, t(), op()} | {:error, reason()}
  def apply(doc, op) when is_map(op) do
    cond do
      :erlang.external_size(op) > @max_op_bytes ->
        {:error, {:invalid, "operation larger than #{@max_op_bytes} bytes"}}

      not is_binary(op["type"]) ->
        {:error, {:invalid, "operation without a type"}}

      true ->
        run(doc, op["type"], op)
    end
  end

  def apply(_doc, _op), do: {:error, {:invalid, "operation must be a map"}}

  defp run(doc, "set_field", %{"field" => field} = op) when field in @fields do
    case check_field(field, op["value"]) do
      :ok -> {:ok, Map.put(doc, field, op["value"]), op}
      error -> error
    end
  end

  defp run(_doc, "set_field", _op),
    do: {:error, {:invalid, "set_field takes a field in #{Enum.join(@fields, ", ")}"}}

  defp run(doc, "add_condition", %{"condition" => condition} = op) when is_map(condition) do
    {eid, doc} = take_id(doc, condition[@eid], "cond", doc["conditions"], @eid)
    condition = condition |> stringify() |> Map.delete(@key) |> Map.put(@eid, eid)
    list = doc["conditions"] || []
    index = clamp(op["index"], list)

    {:ok, Map.put(doc, "conditions", List.insert_at(list, index, condition)),
     op |> Map.put("condition", condition) |> Map.put("index", index)}
  end

  defp run(doc, "remove_condition", %{"id" => eid} = op) when is_binary(eid) do
    update_row(doc, "conditions", @eid, eid, op, fn _condition -> :delete end)
  end

  defp run(doc, "set_condition", %{"id" => eid, "field" => field} = op)
       when is_binary(eid) and is_binary(field) and field not in [@eid, @key] do
    update_row(doc, "conditions", @eid, eid, op, &Map.put(&1, field, op["value"]))
  end

  defp run(doc, "replace_condition", %{"id" => eid, "condition" => condition} = op)
       when is_binary(eid) and is_map(condition) do
    condition = condition |> stringify() |> Map.delete(@key) |> Map.put(@eid, eid)

    update_row(doc, "conditions", @eid, eid, Map.put(op, "condition", condition), fn before ->
      if Map.has_key?(before, @key), do: Map.put(condition, @key, before[@key]), else: condition
    end)
  end

  defp run(doc, "add_header", %{"row" => row} = op) when is_map(row) do
    {id, doc} = take_id(doc, row["id"], "rh", doc["response_headers"], "id")
    row = header_row(stringify(row), id)
    list = doc["response_headers"] || []
    index = clamp(op["index"], list)

    {:ok, Map.put(doc, "response_headers", List.insert_at(list, index, row)),
     op |> Map.put("row", row) |> Map.put("index", index)}
  end

  defp run(doc, "remove_header", %{"id" => id} = op) when is_binary(id) do
    update_row(doc, "response_headers", "id", id, op, fn _row -> :delete end)
  end

  defp run(doc, "set_header", %{"id" => id, "field" => field} = op)
       when is_binary(id) and field in @header_fields do
    case check_header(field, op["value"]) do
      :ok -> update_row(doc, "response_headers", "id", id, op, &Map.put(&1, field, op["value"]))
      error -> error
    end
  end

  defp run(_doc, "set_header", _op),
    do: {:error, {:invalid, "set_header takes an id and a field in name, value, enabled"}}

  defp run(doc, "set_entry", %{"list" => list, "name" => name} = op)
       when list in @entry_lists and is_binary(name) and name != "" do
    {:ok, Map.update(doc, list, %{name => op["value"]}, &Map.put(&1 || %{}, name, op["value"])),
     op}
  end

  defp run(doc, "remove_entry", %{"list" => list, "name" => name} = op)
       when list in @entry_lists and is_binary(name) do
    if Map.has_key?(doc[list] || %{}, name),
      do: {:ok, Map.update!(doc, list, &Map.delete(&1, name)), op},
      else: {:error, :gone}
  end

  defp run(doc, "rename_entry", %{"list" => list, "from" => from, "to" => to} = op)
       when list in @entry_lists and is_binary(from) and is_binary(to) and to != "" do
    entries = doc[list] || %{}

    cond do
      not Map.has_key?(entries, from) ->
        {:error, :gone}

      from != to and Map.has_key?(entries, to) ->
        {:error, {:invalid, "#{list} already has #{inspect(to)}"}}

      true ->
        {value, entries} = Map.pop(entries, from)
        {:ok, Map.put(doc, list, Map.put(entries, to, value)), op}
    end
  end

  defp run(doc, "set_label", %{"key" => key} = op) when is_binary(key) and key != "" do
    {:ok, Map.update(doc, "labels", %{key => op["value"]}, &Map.put(&1 || %{}, key, op["value"])),
     op}
  end

  defp run(doc, "remove_label", %{"key" => key} = op) when is_binary(key) do
    {:ok, Map.update(doc, "labels", %{}, &Map.delete(&1 || %{}, key)), op}
  end

  defp run(_doc, type, _op), do: {:error, {:invalid, "unknown or incomplete operation #{type}"}}

  # A binary body is base64 text in the document, so it survives the
  # draft's JSON column and an MCP result.
  defp check_field(field, value) when field in @binary_fields and is_binary(value) do
    case Base.decode64(value) do
      {:ok, _bytes} -> :ok
      :error -> {:error, {:invalid, "#{field} must be base64"}}
    end
  end

  defp check_field(_field, _value), do: :ok

  defp check_header("enabled", value) when is_boolean(value), do: :ok
  defp check_header("enabled", _value), do: {:error, {:invalid, "enabled must be true or false"}}
  defp check_header(_field, value) when is_binary(value), do: :ok
  defp check_header(field, _value), do: {:error, {:invalid, "#{field} must be a string"}}

  # Changes the row of `list` whose `key` is `id`; `fun` returns the new
  # row or `:delete`.
  defp update_row(doc, list, key, id, op, fun) do
    rows = doc[list] || []

    case Enum.find_index(rows, &(&1[key] == id)) do
      nil ->
        {:error, :gone}

      index ->
        rows =
          case fun.(Enum.at(rows, index)) do
            :delete -> List.delete_at(rows, index)
            row -> List.replace_at(rows, index, row)
          end

        {:ok, Map.put(doc, list, rows), op}
    end
  end

  # ── reading ─────────────────────────────────────────────────────────────

  defp read(test, field) when is_map(test) do
    case Map.fetch(test, field) do
      {:ok, value} -> value
      :error -> Map.get(test, String.to_existing_atom(field))
    end
  end

  defp field_value(field, value) when field in @binary_fields and is_binary(value),
    do: Base.encode64(value)

  defp field_value(_field, value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp field_value(_field, %DateTime{} = value), do: DateTime.to_iso8601(value)

  defp field_value(_field, value) when is_map(value) and not is_struct(value),
    do: stringify(value)

  defp field_value(_field, value), do: value

  defp stored_value(field, value) when field in @binary_fields and is_binary(value) do
    case Base.decode64(value) do
      {:ok, bytes} -> bytes
      :error -> value
    end
  end

  defp stored_value(_field, value), do: value

  # Stored as the editor stores them: a map, each condition under the key
  # it was read with, a new one under the first free `item_<n>` from its
  # place on.
  defp stored_conditions(conditions) do
    kept = conditions |> Enum.map(& &1[@key]) |> Enum.filter(&is_binary/1) |> MapSet.new()

    {pairs, _used} =
      conditions
      |> Enum.with_index()
      |> Enum.map_reduce(kept, fn {condition, index}, used ->
        key = condition[@key] || free_condition_key(used, index)
        {{key, Map.drop(condition, [@eid, @key])}, MapSet.put(used, key)}
      end)

    Map.new(pairs)
  end

  defp free_condition_key(used, index) do
    key = "item_#{index}"
    if MapSet.member?(used, key), do: free_condition_key(used, index + 1), else: key
  end

  # Stored as a list; an older map shape is read in its keys' number order.
  @doc """
  A test's stored `conditions` (a map keyed by index, or a list) as the
  ordered list of rows the document and its text hold, each row with string
  keys and, when it came from a map, its key under `"_key"`.
  """
  @spec condition_rows(term()) :: [map()]
  def condition_rows(conditions), do: condition_list(conditions)

  defp condition_list(conditions) when is_list(conditions), do: Enum.map(conditions, &stringify/1)

  defp condition_list(conditions) when is_map(conditions) do
    conditions
    |> Enum.sort_by(fn {key, _condition} -> {key_number(key), to_string(key)} end)
    |> Enum.map(fn {key, condition} ->
      condition |> stringify() |> Map.put(@key, to_string(key))
    end)
  end

  defp condition_list(_conditions), do: []

  # A flat `name => value` map (what Save stores), the editor's structured
  # `"<n>" => row` map, or a list of rows.
  defp header_rows(headers, type) do
    headers
    |> raw_rows()
    |> Enum.reject(&(type == "mock" and TestFromExchange.reserved_header?(&1["name"] || "")))
  end

  defp raw_rows(headers) when is_list(headers),
    do: Enum.map(headers, &header_row(stringify(&1), nil))

  defp raw_rows(headers) when is_map(headers) do
    if Enum.any?(headers, fn {_key, value} -> is_map(value) end) do
      headers
      |> Enum.sort_by(fn {key, _row} -> {key_number(key), to_string(key)} end)
      |> Enum.map(fn {_key, row} -> header_row(stringify(row), nil) end)
    else
      headers
      |> Enum.sort_by(fn {name, _value} -> to_string(name) end)
      |> Enum.map(fn {name, value} -> header_row(%{"name" => name, "value" => value}, nil) end)
    end
  end

  defp raw_rows(_headers), do: []

  defp header_row(row, id) do
    %{
      "id" => id || row["id"],
      "name" => to_string(row["name"] || ""),
      "value" => to_string(row["value"] || ""),
      "enabled" => row["enabled"] != false
    }
  end

  defp flat_headers(rows) do
    rows
    |> Enum.filter(&(&1["enabled"] != false and String.trim(&1["name"] || "") != ""))
    |> Map.new(&{&1["name"], &1["value"]})
  end

  defp entries(map) when is_map(map), do: stringify(map)
  defp entries(_map), do: %{}

  defp key_number(key) do
    case Regex.run(~r/(\d+)\z/, to_string(key)) do
      [_, digits] -> String.to_integer(digits)
      _ -> 0
    end
  end

  # ── editing ids ─────────────────────────────────────────────────────────

  defp mint_missing(doc) do
    {conditions, doc} = mint(doc["conditions"], doc, @eid, "cond")
    {rows, doc} = mint(doc["response_headers"], doc, "id", "rh")
    doc |> Map.put("conditions", conditions) |> Map.put("response_headers", rows)
  end

  defp mint(rows, doc, key, prefix) do
    Enum.map_reduce(rows, doc, fn row, doc ->
      {id, doc} = take_id(doc, row[key], prefix, [], key)
      {Map.put(row, key, id), doc}
    end)
  end

  # A given id is kept unless a row of the list has it already; otherwise
  # one is minted from the counter.
  defp take_id(doc, given, prefix, rows, key) when is_binary(given) and given != "" do
    if Enum.any?(rows || [], &(&1[key] == given)),
      do: take_id(doc, nil, prefix, rows, key),
      else: {given, bump_past(doc, given)}
  end

  defp take_id(doc, _given, prefix, _rows, _key) do
    seq = (doc[@seq] || 0) + 1
    {"#{prefix}-#{seq}", Map.put(doc, @seq, seq)}
  end

  defp bump_past(doc, given) do
    case Regex.run(~r/-(\d+)\z/, given) do
      [_, digits] ->
        Map.update(doc, @seq, String.to_integer(digits), &max(&1, String.to_integer(digits)))

      _ ->
        doc
    end
  end

  defp clamp(index, list) when is_integer(index) and index >= 0, do: min(index, length(list))
  defp clamp(_index, list), do: length(list)

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
