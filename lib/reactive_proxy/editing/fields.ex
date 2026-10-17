defmodule ReactiveProxy.Editing.Fields do
  @moduledoc """
  The field an editing operation sets, as `{node, field}`: what the
  session shows as "typing in" (`Editing.Session`). Pure.

  The node is a step's or container's id, a branch's, catch's or
  condition's editing id, `"meta"` for the pipeline's own fields or
  `"labels"` for a label value. A step's plugin settings are one field,
  `{id, "settings"}`: they travel as one `set_settings` operation.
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

  def keys_of(%{"type" => "set_condition", "id" => eid, "field" => field})
      when is_binary(eid) and is_binary(field),
      do: [{eid, field}]

  def keys_of(%{"type" => "set_meta", "field" => field}) when is_binary(field),
    do: [{"meta", field}]

  def keys_of(%{"type" => "set_label", "key" => key}) when is_binary(key), do: [{"labels", key}]
  def keys_of(_op), do: []
end
