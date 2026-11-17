defmodule AlterneraProxy.Pipelines.ApiDefinitions.DraftDocument do
  @moduledoc """
  An API definition (`Pipelines.ApiDefinition`) as an editing session
  holds it (`Editing.Kinds.ApiDefinition`): a string-keyed map of what the
  Workbench tab edits, and the operations that change it. Pure; the API
  definition counterpart of `Testing.TestDocument`.

  ## Shape

    * `"source"`: the OpenAPI document's YAML text, as written;
    * `"name"`, `"description"`, `"namespace"`, `"base_path"`,
      `"reverse_site_id"` (text or nil) and `"hosts"` (a list of text):
      the settings;
    * `"labels"`: `key => value`.

  The parsed `document` is not in it: the resource reads it from `source`
  on save (`YamlSource.Change`). Nor are the fields the system keeps
  (`revision`, `schema_revisions`).

  ## Operations

  A string-keyed map with a `"type"`:

      set_field   field, value      (the text is one field: the later write wins)
      set_label   key, value        remove_label key

  Anything malformed is `{:invalid, message}`; a label that is not there
  is `:gone`. Nothing is held.
  """

  @type t :: %{String.t() => term()}
  @type op :: %{String.t() => term()}
  @type reason :: :gone | {:invalid, String.t()}

  @text_fields ~w(source name description namespace base_path reverse_site_id)
  @fields @text_fields ++ ["hosts"]
  @max_op_bytes 4 * 1024 * 1024

  @doc "The settings and text fields a `set_field` may set."
  @spec fields() :: [String.t()]
  def fields, do: @fields

  @doc """
  The document of a definition: an `ApiDefinition` struct, or a map with
  atom or string keys (a new definition's seed).
  """
  @spec from_stored(map()) :: t()
  def from_stored(definition) when is_map(definition) do
    @text_fields
    |> Map.new(fn field -> {field, text(read(definition, field))} end)
    |> Map.put("source", read(definition, "source") || "")
    |> Map.put("hosts", Enum.map(read(definition, "hosts") || [], &to_string/1))
    |> Map.put("labels", stringify(read(definition, "labels") || %{}))
  end

  @doc "A document for a definition not saved yet, from its seed."
  @spec new(map()) :: t()
  def new(seed \\ %{}), do: from_stored(seed)

  @doc "The document as the `:create` and `:update` actions take it: atom keys."
  @spec to_stored(t()) :: map()
  def to_stored(doc) do
    %{
      source: doc["source"] || "",
      name: doc["name"],
      description: blank_nil(doc["description"]),
      namespace: doc["namespace"],
      base_path: blank_nil(doc["base_path"]),
      reverse_site_id: blank_nil(doc["reverse_site_id"]),
      hosts: doc["hosts"] || [],
      labels: doc["labels"] || %{}
    }
  end

  @doc """
  The stored fields `doc` changes against `base`: what a save writes, so a
  field changed meanwhile and not by the draft is left as it is.
  """
  @spec changed_fields(t(), t()) :: map()
  def changed_fields(doc, base) do
    before = to_stored(base)
    Map.filter(to_stored(doc), fn {field, value} -> Map.get(before, field) != value end)
  end

  @doc """
  Applies `op`: the new document and the operation as applied, or why it
  was refused.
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

  defp run(doc, "set_field", %{"field" => "hosts", "value" => hosts} = op) do
    if is_list(hosts) and Enum.all?(hosts, &is_binary/1),
      do: {:ok, Map.put(doc, "hosts", hosts), op},
      else: {:error, {:invalid, "hosts is a list of text"}}
  end

  defp run(doc, "set_field", %{"field" => field, "value" => value} = op)
       when field in @text_fields do
    if is_binary(value) or is_nil(value),
      do: {:ok, Map.put(doc, field, if(field == "source", do: value || "", else: value)), op},
      else: {:error, {:invalid, "#{field} is text"}}
  end

  defp run(_doc, "set_field", _op),
    do: {:error, {:invalid, "set_field takes a field in #{Enum.join(@fields, ", ")} and a value"}}

  defp run(doc, "set_label", %{"key" => key, "value" => value} = op)
       when is_binary(key) and is_binary(value) do
    if String.trim(key) == "",
      do: {:error, {:invalid, "a label needs a key"}},
      else: {:ok, Map.update(doc, "labels", %{key => value}, &Map.put(&1, key, value)), op}
  end

  defp run(doc, "remove_label", %{"key" => key} = op) when is_binary(key) do
    if Map.has_key?(doc["labels"] || %{}, key),
      do: {:ok, Map.update!(doc, "labels", &Map.delete(&1, key)), op},
      else: {:error, :gone}
  end

  defp run(_doc, type, _op), do: {:error, {:invalid, "unknown operation #{inspect(type)}"}}

  defp read(map, field) do
    case Map.fetch(map, field) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_existing_atom(field))
    end
  end

  defp text(nil), do: nil
  defp text(value), do: to_string(value)

  defp blank_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_nil(value), do: value

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), to_string(v)} end)
end
