defmodule AlterneraWeb.TestsLive.EditorSync do
  @moduledoc """
  The tests editor (`TestsLive.Editor`) and its editing session
  (`Alternera.Editing.Session`, kind `:test`): the test document
  (`Testing.TestDocument`) as this viewer may see it, the editor's
  working copy built from it, and the document the working copy stands
  for. Pure.

  The session's document holds the real values. A viewer who may not see
  the tenant's masked values (`MaskingAccess`) is shown them masked, the
  way the editor has always shown a stored test (`display_doc/2`, the rule
  of `Testing.TestMasking`). The editor compares what it shows with what it
  holds (`Editing.TestDiff`, field by field), never with the real
  document, so a value the viewer did not touch is never sent, and a mask
  token is written over a real value only where the viewer edited that
  field.

  `shown` is that comparison's base: the document as this editor showed
  it, normalised the way the working copy is (`normalize/1`). It follows
  the editor's own operations as they were sent (a value the viewer typed
  over a masked one stays what was typed, not its mask), and takes the
  places another participant's operations touched from the masked document
  (`follow/3`).

  The working copy keeps the editor's UI keys: a condition keeps its key by
  its editing id (`"_eid"`), a response header row by its `"id"`, so an
  input another participant's change does not touch keeps its DOM id. Response
  header rows are ordered by `"_pos"`, which `state_from_doc/2` sets from
  the document's order; a row is never re-keyed by a move.
  """

  alias Alternera.DataMasker
  alias Alternera.Testing.TestDocument
  alias Alternera.Testing.TestMasking
  alias AlterneraWeb.Components.ConditionEditor
  alias AlterneraWeb.EditingPostedFields

  @binary_fields ~w(request_binary_body response_binary_body)
  @atom_fields ~w(type request_storage_type response_storage_type)
  @storage_types ~w(inline_text inline_binary file)
  @types ~w(mock spy probe assert)

  @header_row_keys ~w(id name value enabled)

  # ── what this viewer sees ───────────────────────────────────────────────

  @doc """
  The document masked under `scope` (`MaskedValue`'s): header and query
  values the tenant masks, the bodies' masked spans, a probe's URL query,
  the values inside conditions and assertions and the source snapshot. A
  blank value stays blank (it hides nothing). `:unmasked` returns it as it
  is.
  """
  @spec display_doc(TestDocument.t(), term()) :: TestDocument.t()
  def display_doc(doc, :unmasked), do: doc

  def display_doc(doc, scope) do
    doc
    |> Map.drop(["response_headers", "request_headers", "query_params"])
    |> TestMasking.mask_changes(scope)
    |> Map.put(
      "response_headers",
      Enum.map(doc["response_headers"] || [], &mask_header_row(&1, scope))
    )
    |> Map.put("request_headers", mask_entries(doc["request_headers"], :header, scope))
    |> Map.put("query_params", mask_entries(doc["query_params"], :query, scope))
  end

  defp mask_header_row(%{"name" => name, "value" => value} = row, scope)
       when is_binary(name) and is_binary(value) and value != "" do
    if TestMasking.masked_key?(:header, name, scope),
      do: Map.put(row, "value", DataMasker.mask_value()),
      else: row
  end

  defp mask_header_row(row, _scope), do: row

  defp mask_entries(entries, kind, scope) when is_map(entries) do
    Map.new(entries, fn
      {name, value} when is_binary(value) and value != "" ->
        if TestMasking.masked_key?(kind, to_string(name), scope),
          do: {name, DataMasker.mask_value()},
          else: {name, value}

      pair ->
        pair
    end)
  end

  defp mask_entries(_entries, _kind, _scope), do: %{}

  @doc """
  The "Changes in this draft" items (`Editing.TestDraftDiff`) with their
  values masked under `scope`, as the rest of the editor shows them.
  """
  @spec mask_items([map()], term()) :: [map()]
  def mask_items(items, :unmasked), do: items
  def mask_items(items, scope), do: Enum.map(items, &mask_item(&1, scope))

  defp mask_item(%{node: "meta", field: field} = item, scope) do
    mask = fn value -> Map.get(display_doc(%{field => value}, scope), field, value) end
    %{item | from: mask.(item.from), to: mask.(item.to)}
  end

  defp mask_item(%{node: "match"} = item, scope),
    do: %{
      item
      | from: TestMasking.mask_typed(item.from, scope),
        to: TestMasking.mask_typed(item.to, scope)
    }

  defp mask_item(%{node: "response_headers"} = item, scope) do
    mask = fn
      %{} = row -> mask_header_row(row, scope)
      other -> other
    end

    %{item | from: mask.(item.from), to: mask.(item.to)}
  end

  defp mask_item(%{node: list, field: name} = item, scope)
       when list in ["request_headers", "query_params"] do
    kind = if list == "query_params", do: :query, else: :header
    mask = fn value -> mask_entries(%{name => value}, kind, scope) |> Map.get(name) end
    %{item | from: mask.(item.from), to: mask.(item.to)}
  end

  defp mask_item(item, _scope), do: item

  # ── the comparison's base ───────────────────────────────────────────────

  # ── another participant's value in a field this page shows ───────────────────

  @doc """
  The values another participant's operations changed in fields this page
  shows as text, as `EditingFocus` takes them (`editing:field-value`):
  `%{node, field, input, from, to}`, `input` the index of the control
  among the field's value controls, `from` and `to` as this viewer sees
  them (`shown` before and after the operations). LiveView never patches
  the value of a focused input, so the page puts `to` into the control
  itself, while it still holds `from` (its user has not typed there).
  A test's field is `{"meta", field}`, a response header row's name and
  value `{id, "header"}` (inputs 0 and 1), a request header's or query
  parameter's value `{list, name}` (input 1).
  """
  @spec field_values(TestDocument.t(), TestDocument.t(), [map()]) :: [map()]
  def field_values(before, after_ops, ops) do
    ops
    |> Enum.flat_map(&field_value(before, after_ops, &1))
    |> Enum.uniq_by(&{&1.node, &1.field, &1.input})
  end

  defp field_value(before, after_ops, %{"type" => "set_field", "field" => field}) do
    value_change("meta", field, 0, before[field], after_ops[field])
  end

  defp field_value(before, after_ops, %{"type" => "set_header", "id" => id, "field" => field})
       when field in ["name", "value"] do
    row = fn doc -> Enum.find(doc["response_headers"] || [], &(&1["id"] == id)) || %{} end
    input = if field == "name", do: 0, else: 1
    value_change(id, "header", input, row.(before)[field], row.(after_ops)[field])
  end

  defp field_value(before, after_ops, %{"type" => "set_entry", "list" => list, "name" => name}) do
    value_change(list, name, 1, get_in(before, [list, name]), get_in(after_ops, [list, name]))
  end

  defp field_value(_before, _after, _op), do: []

  defp value_change(node, field, input, from, to),
    do: EditingPostedFields.change(node, field, input, from, to)

  @doc """
  The test's fields another participant's operations set: what a Save must not
  take from the submitted form unless this page's user changed them since
  (`take_posted/4`).
  """
  @spec fields_set([map()]) :: [String.t()]
  def fields_set(ops), do: for(%{"type" => "set_field", "field" => field} <- ops, do: field)

  @doc "The posted form fields an event may take (`AlterneraWeb.EditingPostedFields`)."
  @spec take_posted(map(), :change | :save, keyword()) :: map()
  defdelegate take_posted(params, event, opts), to: EditingPostedFields, as: :take

  @doc "A document as the working copy holds it, and back: what a diff compares."
  @spec normalize(TestDocument.t()) :: TestDocument.t()
  def normalize(doc), do: doc |> state_from_doc(%{}) |> wanted_doc()

  @doc """
  `shown` after another participant's operations: each place they touched (a
  field, a condition or header row by id, an entry or label by name) as it
  is in `display` (`normalize(display_doc(doc, scope))` of the session's
  document after them). Everything else stays as this editor showed it.
  """
  @spec follow(TestDocument.t(), TestDocument.t(), [map()]) :: TestDocument.t()
  def follow(shown, display, ops), do: Enum.reduce(ops, shown, &touch(&2, display, &1))

  defp touch(shown, display, %{"type" => "set_field", "field" => field}),
    do: Map.put(shown, field, display[field])

  defp touch(shown, display, %{"type" => type} = op)
       when type in ~w(add_condition remove_condition set_condition replace_condition) do
    id = op["id"] || get_in(op, ["condition", "_eid"])
    sync_row(shown, display, "conditions", "_eid", id)
  end

  defp touch(shown, display, %{"type" => type} = op)
       when type in ~w(add_header remove_header set_header) do
    id = op["id"] || get_in(op, ["row", "id"])
    sync_row(shown, display, "response_headers", "id", id)
  end

  defp touch(shown, display, %{"type" => type, "list" => list} = op)
       when type in ~w(set_entry remove_entry rename_entry) do
    [op["name"], op["from"], op["to"]]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(shown, &sync_entry(&2, display, list, &1))
  end

  defp touch(shown, display, %{"type" => type, "key" => key})
       when type in ~w(set_label remove_label),
       do: sync_entry(shown, display, "labels", key)

  defp touch(shown, _display, _op), do: shown

  defp sync_row(shown, _display, _list, _key, nil), do: shown

  defp sync_row(shown, display, list, key, id) do
    rows = shown[list] || []
    wanted = Enum.find(display[list] || [], &(&1[key] == id))
    index = Enum.find_index(rows, &(&1[key] == id))

    rows =
      case {wanted, index} do
        {nil, nil} ->
          rows

        {nil, index} ->
          List.delete_at(rows, index)

        {row, nil} ->
          at = Enum.find_index(display[list], &(&1[key] == id)) || length(rows)
          List.insert_at(rows, min(at, length(rows)), row)

        {row, index} ->
          List.replace_at(rows, index, row)
      end

    Map.put(shown, list, rows)
  end

  defp sync_entry(shown, display, list, name) do
    entries = shown[list] || %{}

    entries =
      case Map.fetch(display[list] || %{}, name) do
        {:ok, value} -> Map.put(entries, name, value)
        :error -> Map.delete(entries, name)
      end

    Map.put(shown, list, entries)
  end

  @key_fields ~w(type field name param_name header_name)

  @doc """
  `ops` with the mask token sent along where a value shown as the token
  changes the name it belongs to: a response header row renamed, an entry
  renamed, a header or query condition pointed at another name. Without
  it the session would keep the hidden value under the new name, where
  the tenant may not mask it; with it the save restores the token only
  where the name is the stored one, and refuses it elsewhere
  (`Testing.Changes.RestoreMaskedWrites`). For a viewer who is shown the
  stored values (`permitted?`) `ops` stay as they are.
  """
  @spec guard_masked_renames([map()], TestDocument.t(), boolean()) :: [map()]
  def guard_masked_renames(ops, _wanted, true), do: ops

  def guard_masked_renames(ops, wanted, false) do
    token = DataMasker.mask_value()

    Enum.flat_map(ops, fn
      %{"type" => "set_header", "field" => "name", "id" => id} = op ->
        row = Enum.find(wanted["response_headers"] || [], &(&1["id"] == id))

        if row && row["value"] == token,
          do: [op, %{"type" => "set_header", "id" => id, "field" => "value", "value" => token}],
          else: [op]

      %{"type" => "rename_entry", "list" => list, "to" => to} = op ->
        if get_in(wanted, [list, to]) == token,
          do: [op, %{"type" => "set_entry", "list" => list, "name" => to, "value" => token}],
          else: [op]

      %{"type" => "set_condition", "field" => field, "id" => id} = op when field in @key_fields ->
        condition = Enum.find(wanted["conditions"] || [], &(&1["_eid"] == id))

        if condition && condition["value"] == token,
          do: [op, %{"type" => "set_condition", "id" => id, "field" => "value", "value" => token}],
          else: [op]

      op ->
        [op]
    end)
    |> Enum.uniq()
  end

  # ── the working copy ────────────────────────────────────────────────────

  @doc """
  The editor's working copy from a document: its fields on `base` (the
  test the editor holds, for the fields the document has not, and for the
  UI keys of its conditions and response header rows).
  """
  @spec state_from_doc(TestDocument.t(), map()) :: map()
  def state_from_doc(doc, base) do
    fields =
      Map.new(TestDocument.fields(), fn field ->
        {String.to_existing_atom(field), state_value(field, doc[field])}
      end)

    base
    |> Map.merge(fields)
    |> Map.put(:conditions, condition_map(doc["conditions"] || [], Map.get(base, :conditions)))
    |> Map.put(
      :response_headers,
      header_map(doc["response_headers"] || [], Map.get(base, :response_headers))
    )
    |> Map.put(:request_headers, doc["request_headers"] || %{})
    |> Map.put(:query_params, doc["query_params"] || %{})
    |> Map.put(:labels, doc["labels"] || %{})
  end

  defp state_value(field, value) when field in @binary_fields and is_binary(value) do
    case Base.decode64(value) do
      {:ok, bytes} -> bytes
      :error -> value
    end
  end

  defp state_value("type", value) when value in @types, do: String.to_existing_atom(value)

  defp state_value(field, value)
       when field in ~w(request_storage_type response_storage_type) and value in @storage_types,
       do: String.to_existing_atom(value)

  defp state_value("assertions", list) when is_list(list) do
    list |> Enum.with_index() |> Map.new(fn {item, index} -> {"item_#{index}", item} end)
  end

  defp state_value("assertions", nil), do: %{}
  defp state_value(_field, value), do: value

  # The conditions under the keys the editor shows them by: a known editing
  # id keeps its key; a condition the editor showed before the session
  # named it takes the next of those keys in order; a new one the first
  # free `item_<n>`.
  defp condition_map(conditions, shown) do
    shown = if is_map(shown), do: shown, else: %{}

    by_eid = for {key, %{"_eid" => eid}} <- shown, into: %{}, do: {eid, key}

    unnamed =
      shown
      |> Enum.reject(fn {_key, condition} ->
        is_map(condition) and Map.has_key?(condition, "_eid")
      end)
      |> Enum.sort_by(fn {key, _condition} ->
        {ConditionEditor.key_number(key), to_string(key)}
      end)
      |> Enum.map(&elem(&1, 0))

    {pairs, _unnamed} =
      Enum.map_reduce(conditions, unnamed, fn condition, unnamed ->
        case {Map.fetch(by_eid, condition["_eid"]), unnamed} do
          {{:ok, key}, unnamed} -> {{key, condition}, unnamed}
          {:error, [key | rest]} -> {{key, condition}, rest}
          {:error, []} -> {{nil, condition}, []}
        end
      end)

    fill_keys(pairs, &"item_#{&1}")
  end

  # Response header rows under the keys the editor shows them by (a known
  # row id keeps its key, a new row the first free number), each with its
  # place in the document's order as `"_pos"`.
  defp header_map(rows, shown) do
    shown = if is_map(shown), do: shown, else: %{}
    by_id = for {key, %{"id" => id}} <- shown, into: %{}, do: {id, key}

    rows
    |> Enum.with_index()
    |> Enum.map(fn {row, index} ->
      before = Map.get(shown, Map.get(by_id, row["id"]), %{})

      row =
        row
        |> Map.put("_pos", index)
        |> Map.put("auto_managed", Map.get(before, "auto_managed", false))

      {Map.get(by_id, row["id"]), row}
    end)
    |> fill_keys(&Integer.to_string/1)
  end

  # Keys for the pairs without one: the pair's index in the form `name`
  # gives, else past the highest number in use.
  defp fill_keys(pairs, name) do
    used = for {key, _row} <- pairs, key, into: MapSet.new(), do: key

    {map, _used} =
      pairs
      |> Enum.with_index()
      |> Enum.reduce({%{}, used}, fn
        {{nil, row}, index}, {map, used} ->
          key = free_key(used, name.(index), name)
          {Map.put(map, key, row), MapSet.put(used, key)}

        {{key, row}, _index}, {map, used} ->
          {Map.put(map, key, row), used}
      end)

    map
  end

  defp free_key(used, candidate, name) do
    if MapSet.member?(used, candidate) do
      highest = used |> Enum.map(&ConditionEditor.key_number/1) |> Enum.max(fn -> -1 end)
      name.(highest + 1)
    else
      candidate
    end
  end

  @doc """
  The rows of the working copy's response headers in the order the editor
  shows them: by `"_pos"`, then by key number.
  """
  @spec ordered_headers(map() | nil) :: [{String.t(), map()}]
  def ordered_headers(headers) when is_map(headers) do
    Enum.sort_by(headers, fn {key, row} ->
      {row_pos(row, key), ConditionEditor.key_number(key), to_string(key)}
    end)
  end

  def ordered_headers(_headers), do: []

  defp row_pos(%{"_pos" => pos}, _key) when is_number(pos), do: pos
  defp row_pos(_row, key), do: ConditionEditor.key_number(key)

  @doc """
  A `"_pos"` before every row of `headers`: where a row added at the top
  goes.
  """
  @spec top_pos(map() | nil) :: number()
  def top_pos(headers) do
    case ordered_headers(headers) do
      [{key, row} | _] -> row_pos(row, key) - 1
      [] -> 0
    end
  end

  @doc """
  The working copy with an editing id on every condition (`"_eid"`) and
  response header row (`"id"`) that has none yet: unique to this participant,
  never derived from a UI key, which another editor may have too.
  """
  @spec assign_ids(map()) :: map()
  def assign_ids(state) do
    state
    |> Map.update(:conditions, %{}, &put_ids(&1, "_eid", "cond-"))
    |> Map.update(:response_headers, %{}, &put_ids(&1, "id", "rh-"))
  end

  defp put_ids(rows, key, prefix) when is_map(rows) do
    Map.new(rows, fn
      {ui_key, %{} = row} ->
        case row[key] do
          id when is_binary(id) and id != "" -> {ui_key, row}
          _ -> {ui_key, Map.put(row, key, new_id(prefix))}
        end

      pair ->
        pair
    end)
  end

  defp put_ids(rows, _key, _prefix), do: rows

  @doc "An editing id no other participant mints: `prefix` and eight random hex digits after a letter."
  @spec new_id(String.t()) :: String.t()
  def new_id(prefix),
    do: prefix <> "c" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

  @doc """
  The document the working copy stands for. Blank host pattern and
  content encoding are nil, as Save has always stored them.
  """
  @spec wanted_doc(map()) :: TestDocument.t()
  def wanted_doc(state) do
    TestDocument.fields()
    |> Map.new(fn field ->
      {field, doc_value(field, Map.get(state, String.to_existing_atom(field)))}
    end)
    |> Map.put("conditions", wanted_conditions(Map.get(state, :conditions)))
    |> Map.put("response_headers", wanted_headers(Map.get(state, :response_headers)))
    |> Map.put("request_headers", stringify(Map.get(state, :request_headers) || %{}))
    |> Map.put("query_params", stringify(Map.get(state, :query_params) || %{}))
    |> Map.put("labels", stringify(Map.get(state, :labels) || %{}))
  end

  defp doc_value(field, value) when field in @binary_fields and is_binary(value),
    do: Base.encode64(value)

  defp doc_value(field, value) when field in ["host_pattern", "response_content_encoding"] do
    case value do
      text when is_binary(text) -> if String.trim(text) == "", do: nil, else: String.trim(text)
      other -> other
    end
  end

  defp doc_value(field, value)
       when field in @atom_fields and is_atom(value) and not is_nil(value),
       do: Atom.to_string(value)

  defp doc_value(_field, value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp doc_value(_field, %DateTime{} = value), do: DateTime.to_iso8601(value)
  defp doc_value(_field, value) when is_map(value) and not is_struct(value), do: stringify(value)
  defp doc_value(_field, value), do: value

  defp wanted_conditions(conditions) when is_map(conditions) do
    conditions
    |> Enum.filter(fn {_key, condition} -> is_map(condition) end)
    |> Enum.sort_by(fn {key, _condition} -> {ConditionEditor.key_number(key), to_string(key)} end)
    |> Enum.map(fn {_key, condition} -> stringify(condition) end)
  end

  defp wanted_conditions(_conditions), do: []

  defp wanted_headers(headers) when is_map(headers) do
    headers
    |> ordered_headers()
    |> Enum.filter(fn {_key, row} -> is_map(row) end)
    |> Enum.map(fn {_key, row} ->
      row
      |> Map.take(@header_row_keys)
      |> Map.update("name", "", &to_string(&1 || ""))
      |> Map.update("value", "", &to_string(&1 || ""))
      |> Map.put("enabled", Map.get(row, "enabled", true) != false)
    end)
  end

  defp wanted_headers(_headers), do: []

  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value
end
