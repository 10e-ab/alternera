defmodule AlterneraProxy.Editing.Fields do
  @moduledoc """
  The field an editing operation sets, as `{node, field}`: what the
  session shows as "typing in" (`Editing.Session`). Pure.

  The node is a step's or container's id, a branch's, catch's or
  condition's editing id, `"meta"` for the pipeline's own fields or
  `"labels"` for a label value (the declared parameters are one field,
  `{"meta", "parameters"}`). A step's plugin settings are one field,
  `{id, "settings"}`: they travel as one `set_settings` operation. A
  condition is one field too, `{eid, "condition"}`: the editor sends a
  changed row as one `replace_condition`, an agent may set one of its
  fields (`set_condition`), and either is someone in that row. A test's
  response header row is `{id, "header"}`, a request header or query
  parameter `{list, name}`.
  Structural operations (insert, move, remove) set no field.
  """

  @type key :: {String.t(), String.t()}

  @doc "The fields an operation sets; `[]` for a structural one."
  @spec keys_of(map()) :: [key()]
  def keys_of(%{"type" => "set_node", "id" => id, "field" => field})
      when is_binary(id) and is_binary(field),
      do: [{id, field}]

  def keys_of(%{"type" => "set_settings", "id" => id}) when is_binary(id), do: [{id, "settings"}]

  def keys_of(%{"type" => "set_branch", "branch" => eid, "field" => field})
      when is_binary(eid) and is_binary(field),
      do: [{eid, field}]

  def keys_of(%{"type" => "set_catch", "catch" => eid, "field" => field})
      when is_binary(eid) and is_binary(field),
      do: [{eid, field}]

  def keys_of(%{"type" => "set_cache", "id" => id, "field" => field})
      when is_binary(id) and is_binary(field),
      do: [{id, field}]

  def keys_of(%{"type" => type, "id" => eid})
      when type in ["set_condition", "replace_condition"] and is_binary(eid),
      do: [{eid, "condition"}]

  def keys_of(%{"type" => "set_meta", "field" => field}) when is_binary(field),
    do: [{"meta", field}]

  def keys_of(%{"type" => "set_label", "key" => key}) when is_binary(key), do: [{"labels", key}]

  def keys_of(%{"type" => "set_parameters"}), do: [{"meta", "parameters"}]
  def keys_of(%{"type" => "set_context"}), do: [{"meta", "context"}]

  # A test's (`Testing.TestDocument`): a field, a response header row, a
  # request header or query parameter by name.
  def keys_of(%{"type" => "set_field", "field" => field}) when is_binary(field),
    do: [{"meta", field}]

  def keys_of(%{"type" => "set_header", "id" => id}) when is_binary(id), do: [{id, "header"}]

  def keys_of(%{"type" => "set_entry", "list" => list, "name" => name})
      when is_binary(list) and is_binary(name),
      do: [{list, name}]

  def keys_of(%{"type" => "rename_entry", "list" => list, "to" => name})
      when is_binary(list) and is_binary(name),
      do: [{list, name}]

  def keys_of(_op), do: []

  @doc """
  Where an operation landed, as `{node, field}`: the field it sets
  (`keys_of/1`), else the node or list it names with field nil.
  """
  @spec place(map()) :: {String.t() | nil, String.t() | nil}
  def place(op) do
    case keys_of(op) do
      [{node, field} | _] -> {node, field}
      [] -> {op["id"] || op["list"] || op["owner"] || op["key"], nil}
    end
  end
end
