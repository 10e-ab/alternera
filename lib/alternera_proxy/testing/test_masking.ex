defmodule AlterneraProxy.Testing.TestMasking do
  @moduledoc """
  Masks a `AlterneraProxy.Testing.Test`'s recorded response and matching data
  for a caller who may not see the tenant's values unmasked
  (`AlterneraProxy.MaskingAccess`), and restores the mask token on write so
  such a caller can save a test they read masked back without overwriting a
  hidden value with the token itself.

  Applies the same rule HTTP exchanges use: header and query-param VALUES are
  replaced by the tenant's configured `mask_headers` / `mask_query_params`
  lists, and text bodies by `mask_body_patterns` (both via
  `AlterneraProxy.DataMasker`, which already understands the tenant's
  configured lists — never the built-in `sensitive_key?/2` substring
  patterns, which are a different, broader rule used elsewhere).

  What is masked:

    * `response_headers`, `request_headers` (header list), `query_params`
      (query-param list), `response_text_body` and `request_text_body` (body
      patterns), and the query string of a probe's `target_url`
      (`DataMasker.mask_url_query/2`, the query-param list);
    * in `conditions` and `assertions`, the value of every entry that names a
      header or a query param (`header`, `query`, `request_header`,
      `response_header`, `request_query`), the text a body entry compares
      against (`request_body` / `response_body` values, the `expected_value`
      of `request_body_json` / `request_body_xml`), and the query string of
      a `url` or `path` condition's pattern (a test built from an exchange
      stores the path with its query);
    * `source_exchange_snapshot`, the copy of the exchange a test was built
      from: its headers, query params, bodies and the query string of its
      URL.

  `conditions` and `assertions` are untyped JSONB: a map keyed by stringified
  index, a bare list, or the editor's group structure (`"assertions"` and
  `"groups"` lists under a combinator, request assertions under `"request"`)
  — see `AlterneraProxy.Testing.ConditionEvaluator` and the
  `AlterneraProxy.Testing.Assertions.*` modules. An entry is any map with a
  `"type"`; everything else is walked through to find the entries, so header
  and query VALUES are found and replaced entry by entry rather than through
  `DataMasker.mask_headers/2` directly on the whole field.

  The JSON:API and MCP surfaces call this via
  `AlterneraProxy.Testing.Preparations.MaskApiResults` and
  `AlterneraProxy.Mcp.TestingTools`. The web application reads the primary
  `:read` action, which stays raw, and masks what it loaded before rendering
  it (`AlterneraProxy.Testing.TestDisplayMasking`), so this module
  must never be wired into `:read`.

  `AlterneraProxy.Testing.Changes.RestoreMaskedWrites` is the write-side
  counterpart, using `restore/4` below.
  """

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Settings.Defaults
  alias Ash.Error.Changes.InvalidAttribute

  @mask_value Defaults.mask_value()

  @header_fields [:response_headers, :request_headers]
  @query_fields [:query_params]
  @body_fields [:response_text_body, :request_text_body]
  @url_fields [:target_url]
  @typed_fields [:conditions, :assertions]
  @snapshot_fields [:source_exchange_snapshot]

  # Entry types whose "value" belongs to a named header or query param.
  @header_types ["header", "request_header", "response_header"]
  @query_types ["query", "request_query"]
  @keyed_types @header_types ++ @query_types

  # Entry types that hold a text masked in part, the keys holding it and
  # what it is: body text (the body patterns) or a URL (its query string).
  @text_keys %{
    "request_body" => [{"value", :body}],
    "response_body" => [{"value", :body}],
    "step_summary" => [{"value", :body}],
    "step_input" => [{"value", :body}],
    "step_output" => [{"value", :body}],
    "request_body_json" => [{"expected_value", :body}],
    "request_body_xml" => [{"expected_value", :body}],
    "url" => [{"pattern", :url}, {"value", :url}],
    "path" => [{"pattern", :url}, {"value", :url}]
  }

  @typedoc "The reason tag (`vars[:masked_write]`) of an error `restore/4` adds."
  @type refusal :: :no_stored_value | :text_edited

  # ---- read side ---------------------------------------------------------

  @doc """
  `test` with its header, query-param and body fields, and the values inside
  `conditions` and `assertions`, masked under `scope` (see the module doc).
  `:unmasked` and any other field are left alone.
  """
  @spec mask(map(), AlterneraProxy.DataMasker.scope()) :: map()
  def mask(test, scope), do: mask_fields(test, scope, & &1)

  @doc """
  `mask/2` for a map with STRING keys: the `changes` of a test's version
  record, which holds the same fields under their names as strings.
  """
  @spec mask_changes(map(), AlterneraProxy.DataMasker.scope()) :: map()
  def mask_changes(changes, scope), do: mask_fields(changes, scope, &Atom.to_string/1)

  defp mask_fields(record, :unmasked, _key), do: record

  defp mask_fields(%{} = record, scope, key) do
    record
    |> mask_each(@header_fields, key, &DataMasker.mask_headers(&1, scope))
    |> mask_each(@query_fields, key, &DataMasker.mask_query_params(&1, scope))
    |> mask_each(@body_fields, key, &mask_text(&1, :body, scope))
    |> mask_each(@url_fields, key, &mask_text(&1, :url, scope))
    |> mask_each(@typed_fields, key, &mask_typed(&1, scope))
    |> mask_each(@snapshot_fields, key, &mask_snapshot(&1, scope))
  end

  defp mask_fields(record, _scope, _key), do: record

  # `AlterneraProxy.Pipelines.ExchangeSnapshot`: the exchange's fields under
  # their names as strings, which are the names the test's own fields have.
  defp mask_snapshot(%{} = snapshot, scope) do
    snapshot
    |> mask_fields(scope, &Atom.to_string/1)
    |> mask_field("url", &mask_text(&1, :url, scope))
  end

  defp mask_snapshot(other, _scope), do: other

  defp mask_each(record, fields, key, fun) do
    Enum.reduce(fields, record, fn field, acc -> mask_field(acc, key.(field), fun) end)
  end

  # Only a field the record has, holding something maskable: a version's
  # changes carry the changed fields only, and a thin row may hold
  # `%Ash.NotLoaded{}`.
  defp mask_field(record, field, fun) do
    case Map.fetch(record, field) do
      {:ok, value} when is_binary(value) -> Map.put(record, field, fun.(value))
      {:ok, %{} = value} when not is_struct(value) -> Map.put(record, field, fun.(value))
      {:ok, value} when is_list(value) -> Map.put(record, field, fun.(value))
      _ -> record
    end
  end

  @doc """
  The entries of a `conditions` / `assertions` value masked under `scope`,
  whatever shape holds them (see the module doc).
  """
  @spec mask_typed(term(), AlterneraProxy.DataMasker.scope()) :: term()
  def mask_typed(typed, :unmasked), do: typed
  def mask_typed(typed, scope), do: walk(typed, &mask_entry(&1, scope))

  # An entry is a map with a "type"; it is handed to `fun` whole and not
  # walked into (a `json_schema` assertion's schema has "type" keys of its
  # own). Anything else is a container.
  defp walk(%{"type" => type} = entry, fun) when is_binary(type), do: fun.(entry)

  defp walk(%{} = container, fun) when not is_struct(container) do
    Map.new(container, fn {key, value} -> {key, walk(value, fun)} end)
  end

  defp walk(list, fun) when is_list(list), do: Enum.map(list, &walk(&1, fun))
  defp walk(other, _fun), do: other

  # A spy on a header holds that header's value, whichever way it looks.
  defp mask_entry(%{"type" => type, "part" => "header"} = entry, scope)
       when type in ["step_input", "step_output"] do
    mask_value_by_key(entry, entry_key(entry), &DataMasker.mask_headers(&1, scope))
  end

  defp mask_entry(%{"type" => type} = entry, scope) when type in @header_types do
    mask_value_by_key(entry, entry_key(entry), &DataMasker.mask_headers(&1, scope))
  end

  defp mask_entry(%{"type" => type} = entry, scope) when type in @query_types do
    mask_value_by_key(entry, entry_key(entry), &DataMasker.mask_query_params(&1, scope))
  end

  defp mask_entry(%{"type" => type} = entry, scope) when is_map_key(@text_keys, type) do
    @text_keys
    |> Map.fetch!(type)
    |> Enum.reduce(entry, fn {key, kind}, acc ->
      case Map.get(acc, key) do
        text when is_binary(text) -> Map.put(acc, key, mask_text(text, kind, scope))
        _ -> acc
      end
    end)
  end

  defp mask_entry(entry, _scope), do: entry

  defp mask_text(text, :body, scope) when is_binary(text), do: DataMasker.mask_body(text, scope)

  defp mask_text(text, :url, scope) when is_binary(text),
    do: DataMasker.mask_url_query(text, scope)

  defp mask_text(other, _kind, _scope), do: other

  # `mask_fun` is `DataMasker.mask_headers/2` or `mask_query_params/2` — both
  # take and return a map, so a single key/value pair round-trips through
  # one to reuse the exact same tenant-list lookup the exchange masking uses.
  # A blank or absent value is a bare existence check (no header/query VALUE
  # to hide), so it is left alone.
  defp mask_value_by_key(entry, key, mask_fun) when is_binary(key) do
    case Map.get(entry, "value") do
      value when is_binary(value) and value != "" ->
        %{^key => masked} = mask_fun.(%{key => value})
        Map.put(entry, "value", masked)

      _ ->
        entry
    end
  end

  defp mask_value_by_key(entry, _key, _mask_fun), do: entry

  @doc """
  Whether `name` is a header (`:header`) or query param (`:query`) whose
  value `scope` masks. Nothing is masked under `:unmasked`.
  """
  @spec masked_key?(:header | :query, term(), AlterneraProxy.DataMasker.scope()) :: boolean()
  def masked_key?(_kind, _name, :unmasked), do: false

  def masked_key?(kind, name, scope) when is_binary(name) and name != "" do
    masked =
      case kind do
        :header -> DataMasker.mask_headers(%{name => ""}, scope)
        :query -> DataMasker.mask_query_params(%{name => ""}, scope)
      end

    Map.get(masked, name) == @mask_value
  end

  def masked_key?(_kind, _name, _scope), do: false

  @doc """
  Which list masks the value of a condition or assertion of `type`:
  `:header`, `:query`, or `nil` for a type that names neither.
  """
  @spec keyed_kind(term()) :: :header | :query | nil
  def keyed_kind(type) when type in @header_types, do: :header
  def keyed_kind(type) when type in @query_types, do: :query
  def keyed_kind(_type), do: nil

  @doc "The header or query-param name a condition or assertion entry is about."
  @spec entry_key(map()) :: String.t() | nil
  def entry_key(%{"type" => t} = e) when t in ["header", "query"],
    do: Map.get(e, "field") || Map.get(e, "name")

  def entry_key(%{"type" => "request_query"} = e),
    do: Map.get(e, "param_name") || Map.get(e, "header_name")

  def entry_key(%{"header_name" => name}), do: name
  def entry_key(%{"param_name" => name}), do: name
  def entry_key(_), do: nil

  # ---- write side: restore the mask token to the stored value ------------

  @doc """
  Restores a mask token round-tripped from a masked read back to the stored
  value, on `changeset` for a caller who reads this tenant's data masked
  (`AlterneraProxy.MaskingAccess.scope/2` for `tenant_id` and `actor`); a
  caller who reads unmasked may write any literal, unchanged.

  The stored values are those of `stored` when it is given, and of the
  record being changed (`changeset.data`) otherwise. `stored` is for a write
  whose hidden values are not on the record yet: a test created from a
  recorded exchange in the web editor, which showed the viewer the masked
  form of attributes it holds server-side. It is a map with the fields under
  their atom names.

  * `response_headers`, `request_headers`, `query_params`, and the entries
    of `conditions` / `assertions` that name a header or a query param: an
    incoming value exactly equal to the mask token is replaced by the STORED
    value for the same key — a header key case-insensitively, a query param
    key exactly, matching how each is matched at request time. When there is
    no stored value for that key (including on create, where nothing is
    stored yet), the changeset fails naming the field.
  * `response_text_body`, `request_text_body`, `target_url`, and the body
    text or URL or path pattern of a condition or assertion: kept as stored when the
    incoming text equals the masked form of the stored text; refused when it
    contains the mask token but is not exactly that masked form, since such
    an edit cannot be proven not to overwrite hidden content.
  * `source_exchange_snapshot`: the same rule, for the snapshot as a whole.

  Every error carries `vars[:masked_write]`, a `t:refusal/0`, for a caller
  that words the refusal itself.
  """
  @spec restore(Ash.Changeset.t(), term(), term(), map() | nil) :: Ash.Changeset.t()
  def restore(changeset, tenant_id, actor, stored \\ nil) do
    restore(changeset, tenant_id, actor, stored, [])
  end

  @doc """
  `restore/4` with `opts[:force_masked]` (default `false`): when true, a
  caller whose OWN scope is `:unmasked` (`AlterneraProxy.MaskingAccess`) is
  still made to restore as if it read `tenant_id`'s data masked.

  For an import of a file `AlterneraProxy.ExportImport.Exporter` marked
  `"masked" => true`: that file's own mask tokens do not mean "no value was
  ever here" for ANY importer, permitted or not, because the file itself
  never held the values — only the export's own scope decided that, and it
  is long gone by the time this import runs. `force_masked` is how the
  importer (`AlterneraProxy.ExportImport.Importer`) says so, through
  `changeset.context`, which only the code building the changeset can set —
  never the input of an API request.
  """
  @spec restore(Ash.Changeset.t(), term(), term(), map() | nil, keyword()) :: Ash.Changeset.t()
  def restore(changeset, tenant_id, actor, stored, opts) do
    actual_scope = MaskingAccess.scope(actor, tenant_id)
    force_masked? = Keyword.get(opts, :force_masked, false)

    case {actual_scope, force_masked?} do
      {:unmasked, false} ->
        changeset

      {scope, _force_masked?} ->
        # A forced restore with an actual `:unmasked` scope has no tenant id
        # of its own to read the tenant's mask lists under — any tenant id
        # picks the same lists a masked read of THIS tenant would, since
        # `DataMasker` only uses it to look up those lists, never to compare
        # against it.
        scope = if scope == :unmasked, do: tenant_id, else: scope
        source = if is_map(stored), do: stored, else: changeset.data

        changeset
        |> restore_each(@header_fields, &restore_map_field(&1, &2, source, :header))
        |> restore_each(@query_fields, &restore_map_field(&1, &2, source, :query))
        |> restore_each(@body_fields, &restore_text_field(&1, &2, source, :body, scope))
        |> restore_each(@url_fields, &restore_text_field(&1, &2, source, :url, scope))
        |> restore_each(@typed_fields, &restore_typed_field(&1, &2, source, scope))
        |> restore_each(@snapshot_fields, &restore_snapshot_field(&1, &2, source, scope))
    end
  end

  defp restore_each(changeset, fields, fun), do: Enum.reduce(fields, changeset, &fun.(&2, &1))

  defp restore_map_field(changeset, field, source, kind) do
    if Ash.Changeset.changing_attribute?(changeset, field) do
      stored = stored_map(source, field)
      new = Ash.Changeset.get_attribute(changeset, field) || %{}

      case restore_map_tokens(new, stored, kind) do
        {:ok, restored} ->
          Ash.Changeset.force_change_attribute(changeset, field, restored)

        {:error, key} ->
          add_masked_write_error(changeset, field, key)
      end
    else
      changeset
    end
  end

  defp stored_map(%{} = data, field) do
    case Map.get(data, field) do
      %{} = value when not is_struct(value) -> value
      _ -> %{}
    end
  end

  defp restore_map_tokens(new, stored, kind) when is_map(new) do
    normalized = Map.new(stored, fn {k, v} -> {normalize_key(kind, k), v} end)

    Enum.reduce_while(new, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      if value == @mask_value do
        case Map.fetch(normalized, normalize_key(kind, key)) do
          {:ok, stored_value} -> {:cont, {:ok, Map.put(acc, key, stored_value)}}
          :error -> {:halt, {:error, key}}
        end
      else
        {:cont, {:ok, Map.put(acc, key, value)}}
      end
    end)
  end

  defp restore_map_tokens(new, _stored, _kind), do: {:ok, new}

  # Header names are case-insensitive (RFC 9110 §5.1); query-param names are
  # matched exactly, as ConditionEvaluator/RequestQueryAssertion match them
  # at request time.
  defp normalize_key(:header, key), do: String.downcase(to_string(key))
  defp normalize_key(:query, key), do: to_string(key)

  defp restore_text_field(changeset, field, source, kind, scope) do
    if Ash.Changeset.changing_attribute?(changeset, field) do
      stored = Map.get(source, field)
      incoming = Ash.Changeset.get_attribute(changeset, field)

      case restore_text(incoming, [stored], kind, scope) do
        {:ok, ^incoming} -> changeset
        {:ok, restored} -> Ash.Changeset.force_change_attribute(changeset, field, restored)
        :error -> add_text_edited_error(changeset, field)
      end
    else
      changeset
    end
  end

  # `incoming` as it is when it holds no mask token; the stored text whose
  # masked form it is; `:error` when it holds the token and is no stored
  # text's masked form.
  defp restore_text(incoming, candidates, kind, scope) do
    if is_binary(incoming) and String.contains?(incoming, @mask_value) do
      candidates
      |> Enum.find(&(is_binary(&1) and mask_text(&1, kind, scope) == incoming))
      |> case do
        nil -> :error
        stored -> {:ok, stored}
      end
    else
      {:ok, incoming}
    end
  end

  defp restore_snapshot_field(changeset, field, source, scope) do
    if Ash.Changeset.changing_attribute?(changeset, field) do
      stored = Map.get(source, field)
      incoming = Ash.Changeset.get_attribute(changeset, field)

      cond do
        not holds_token?(incoming) ->
          changeset

        is_map(stored) and mask_snapshot(stored, scope) == incoming ->
          Ash.Changeset.force_change_attribute(changeset, field, stored)

        true ->
          add_text_edited_error(changeset, field)
      end
    else
      changeset
    end
  end

  defp holds_token?(text) when is_binary(text), do: String.contains?(text, @mask_value)

  defp holds_token?(%{} = map) when not is_struct(map),
    do: Enum.any?(map, fn {_key, value} -> holds_token?(value) end)

  defp holds_token?(list) when is_list(list), do: Enum.any?(list, &holds_token?/1)
  defp holds_token?(_other), do: false

  defp restore_typed_field(changeset, field, source, scope) do
    if Ash.Changeset.changing_attribute?(changeset, field) do
      stored = entries(Map.get(source, field))
      new = Ash.Changeset.get_attribute(changeset, field)

      case restore_walk(new, &restore_entry(&1, stored, scope)) do
        {:ok, restored} ->
          Ash.Changeset.force_change_attribute(changeset, field, restored)

        {:error, {:no_stored_value, key}} ->
          add_masked_write_error(changeset, field, key)

        {:error, :text_edited} ->
          add_text_edited_error(changeset, field)
      end
    else
      changeset
    end
  end

  # Every entry of a stored `conditions` / `assertions` value, in one list.
  defp entries(%{"type" => type} = entry) when is_binary(type), do: [entry]

  defp entries(%{} = container) when not is_struct(container),
    do: container |> Map.values() |> Enum.flat_map(&entries/1)

  defp entries(list) when is_list(list), do: Enum.flat_map(list, &entries/1)
  defp entries(_other), do: []

  # `walk/2` for a `fun` that can refuse: `{:ok, term}` or the first error.
  defp restore_walk(%{"type" => type} = entry, fun) when is_binary(type), do: fun.(entry)

  defp restore_walk(%{} = container, fun) when not is_struct(container) do
    Enum.reduce_while(container, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case restore_walk(value, fun) do
        {:ok, restored} -> {:cont, {:ok, Map.put(acc, key, restored)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp restore_walk(list, fun) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case restore_walk(value, fun) do
        {:ok, restored} -> {:cont, {:ok, [restored | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, restored} -> {:ok, Enum.reverse(restored)}
      error -> error
    end
  end

  defp restore_walk(other, _fun), do: {:ok, other}

  defp restore_entry(%{"type" => type, "value" => @mask_value} = entry, stored, _scope)
       when type in @keyed_types do
    key = entry_key(entry)

    case find_stored_value(stored, entry, key) do
      {:ok, stored_value} -> {:ok, Map.put(entry, "value", stored_value)}
      :error -> {:error, {:no_stored_value, key || type}}
    end
  end

  defp restore_entry(%{"type" => type} = entry, stored, scope)
       when is_map_key(@text_keys, type) do
    same_type = for %{"type" => ^type} = stored_entry <- stored, do: stored_entry

    @text_keys
    |> Map.fetch!(type)
    |> Enum.reduce_while({:ok, entry}, fn {key, kind}, {:ok, acc} ->
      candidates = Enum.map(same_type, &Map.get(&1, key))

      case restore_text(Map.get(acc, key), candidates, kind, scope) do
        {:ok, restored} when is_map_key(acc, key) -> {:cont, {:ok, Map.put(acc, key, restored)}}
        {:ok, _absent} -> {:cont, {:ok, acc}}
        :error -> {:halt, {:error, :text_edited}}
      end
    end)
  end

  defp restore_entry(entry, _stored, _scope), do: {:ok, entry}

  # The stored entry an incoming one stands for: of the same type and about
  # the same header or param. Two such entries may hold different values
  # (the same header asserted in two groups), so the one with the incoming
  # entry's id is preferred where the entries carry ids.
  defp find_stored_value(stored, %{"type" => type} = incoming, key) when is_binary(key) do
    kind = keyed_kind(type)

    candidates =
      Enum.filter(stored, fn entry ->
        Map.get(entry, "type") == type and same_key?(kind, entry_key(entry), key)
      end)

    id = Map.get(incoming, "id")

    case (id && Enum.find(candidates, &(Map.get(&1, "id") == id))) || List.first(candidates) do
      nil -> :error
      entry -> {:ok, Map.get(entry, "value")}
    end
  end

  defp find_stored_value(_stored, _incoming, _key), do: :error

  defp same_key?(kind, a, b) when is_binary(a) and is_binary(b),
    do: normalize_key(kind, a) == normalize_key(kind, b)

  defp same_key?(_kind, _a, _b), do: false

  defp add_masked_write_error(changeset, field, key) do
    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(
        field: field,
        message:
          "#{inspect(key)} has a masked value with no stored value to restore " <>
            "(this test was read masked) — set a real value instead",
        vars: [masked_write: :no_stored_value, key: to_string(key)]
      )
    )
  end

  defp add_text_edited_error(changeset, field) do
    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(
        field: field,
        message:
          "contains masked content read while masked; saving it would risk overwriting " <>
            "data you cannot see. View it unmasked to edit it, or leave it unchanged.",
        vars: [masked_write: :text_edited]
      )
    )
  end
end
