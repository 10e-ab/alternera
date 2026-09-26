defmodule ReactiveProxy.Search.QueryHelper do
  @moduledoc """
  Helper functions for manipulating query structures in the advanced search.

  Provides utilities for:
  - Adding/removing conditions and groups
  - Updating condition values
  - Toggling combinators and NOT flags
  - Navigating query structure paths
  """

  alias ReactiveProxy.Search.Fields

  @doc """
  Returns a default empty query structure.
  """
  def default_query do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => [],
      "groups" => []
    }
  end

  @doc """
  Adds a new `field contains ""` condition to the query at the specified
  path. `field` is the catalogue's `default_field/0`; it defaults to `url`,
  the field HTTP starts on.
  """
  def add_condition(query, path, field \\ "url") do
    new_condition = %{
      "field" => field,
      "operator" => "contains",
      "value" => "",
      "enabled" => true,
      "id" => generate_condition_id()
    }

    update_at_path(query, path, fn group ->
      conditions = Map.get(group, "conditions", [])
      Map.put(group, "conditions", conditions ++ [new_condition])
    end)
  end

  @doc """
  Adds a new condition with specific values to the query at the specified path.
  """
  def add_condition_with_value(query, path, field, operator, value) do
    new_condition = %{
      "field" => field,
      "operator" => operator,
      "value" => value,
      "enabled" => true,
      "id" => generate_condition_id()
    }

    update_at_path(query, path, fn group ->
      conditions = Map.get(group, "conditions", [])
      Map.put(group, "conditions", conditions ++ [new_condition])
    end)
  end

  @doc """
  Removes a condition from the query at the specified path and index.
  """
  def remove_condition(query, path, index) do
    update_at_path(query, path, fn group ->
      conditions = Map.get(group, "conditions", [])
      updated_conditions = List.delete_at(conditions, index)
      Map.put(group, "conditions", updated_conditions)
    end)
  end

  @doc """
  Reorders a condition within a group by moving it from one index to another.
  """
  def reorder_condition(query, path, from_index, to_index) do
    update_at_path(query, path, fn group ->
      conditions = Map.get(group, "conditions", [])

      # Get the condition being moved
      condition = Enum.at(conditions, from_index)

      # Remove it from the old position
      temp_conditions = List.delete_at(conditions, from_index)

      # Insert it at the new position
      reordered_conditions = List.insert_at(temp_conditions, to_index, condition)

      Map.put(group, "conditions", reordered_conditions)
    end)
  end

  @doc """
  Moves a condition from one group to another group.
  """
  def move_condition(query, from_path, to_path, from_index, to_index) do
    # First, get the condition from the source group
    condition = get_condition_at(query, from_path, from_index)

    # Remove it from the source group
    query =
      update_at_path(query, from_path, fn group ->
        conditions = Map.get(group, "conditions", [])
        updated_conditions = List.delete_at(conditions, from_index)
        Map.put(group, "conditions", updated_conditions)
      end)

    # Add it to the destination group
    update_at_path(query, to_path, fn group ->
      conditions = Map.get(group, "conditions", [])
      updated_conditions = List.insert_at(conditions, to_index, condition)
      Map.put(group, "conditions", updated_conditions)
    end)
  end

  # Helper to get a condition at a specific path and index
  defp get_condition_at(query, path, index) do
    group = get_group_at_path(query, path)
    conditions = Map.get(group, "conditions", [])
    Enum.at(conditions, index)
  end

  # Helper to get a group at a specific path
  defp get_group_at_path(query, ""), do: query

  defp get_group_at_path(query, path) do
    parts = String.split(path, ".")
    do_get_at_path(query, parts)
  end

  defp do_get_at_path(data, []), do: data

  defp do_get_at_path(data, ["groups", idx_str | rest]) do
    idx = String.to_integer(idx_str)
    groups = Map.get(data, "groups", [])
    group = Enum.at(groups, idx)
    do_get_at_path(group, rest)
  end

  @doc """
  Updates a condition field at the specified path and index, over the HTTP
  exchange catalogue. See `update_condition_field/5`.
  """
  def update_condition_field(query, path, index, field),
    do: update_condition_field(query, path, index, field, Fields.HttpExchange)

  @doc """
  Updates a condition field at the specified path and index. The operator
  resets to the first one `catalogue.supported_fields()` lists for the new
  field and the value is cleared.
  """
  def update_condition_field(query, path, index, field, catalogue) do
    # Get default operator for the new field
    operator = default_operator_for_field(field, catalogue)

    update_condition_at(query, path, index, fn condition ->
      condition
      |> Map.put("field", field)
      |> Map.put("operator", operator)
      |> Map.put("value", "")
    end)
  end

  @doc """
  Updates a condition operator at the specified path and index.
  """
  def update_condition_operator(query, path, index, operator) do
    update_condition_at(query, path, index, fn condition ->
      Map.put(condition, "operator", operator)
    end)
  end

  @doc """
  Updates a condition value at the specified path and index.
  """
  def update_condition_value(query, path, index, value) do
    update_condition_at(query, path, index, fn condition ->
      Map.put(condition, "value", value)
    end)
  end

  @doc """
  Toggles the combinator (AND <-> OR) at the specified path.
  """
  def toggle_combinator(query, path) do
    update_at_path(query, path, fn group ->
      current = Map.get(group, "combinator", "and")
      new_combinator = if current == "and", do: "or", else: "and"
      Map.put(group, "combinator", new_combinator)
    end)
  end

  @doc """
  Toggles the NOT flag on a group at the specified path.
  """
  def toggle_group_not(query, path) do
    update_at_path(query, path, fn group ->
      current_not = Map.get(group, "not", false)
      Map.put(group, "not", !current_not)
    end)
  end

  @doc """
  Toggles the enabled flag on a condition at the specified path and index.
  """
  def toggle_condition_enabled(query, path, index) do
    update_condition_at(query, path, index, fn condition ->
      current_enabled = Map.get(condition, "enabled", true)
      Map.put(condition, "enabled", !current_enabled)
    end)
  end

  @doc """
  Toggles the enabled flag on a group at the specified path.
  """
  def toggle_group_enabled(query, path) do
    update_at_path(query, path, fn group ->
      current_enabled = Map.get(group, "enabled", true)
      Map.put(group, "enabled", !current_enabled)
    end)
  end

  @doc """
  Adds a new group to the query at the specified path.
  """
  def add_group(query, path) do
    new_group = %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => [],
      "groups" => []
    }

    update_at_path(query, path, fn group ->
      groups = Map.get(group, "groups", [])
      Map.put(group, "groups", groups ++ [new_group])
    end)
  end

  @doc """
  Removes a group from the query at the specified path.
  """
  def remove_group(query, path) do
    # Parse path to get parent path and index
    parts = String.split(path, ".")
    {parent_parts, [_groups, idx_str]} = Enum.split(parts, -2)
    parent_path = Enum.join(parent_parts, ".")
    index = String.to_integer(idx_str)

    update_at_path(query, parent_path, fn group ->
      groups = Map.get(group, "groups", [])
      updated_groups = List.delete_at(groups, index)
      Map.put(group, "groups", updated_groups)
    end)
  end

  @doc """
  Clears all conditions and groups from the query.
  """
  def clear_query(_query) do
    default_query()
  end

  # Private helper functions

  # Update a specific condition at path and index
  defp update_condition_at(query, path, index, update_fn) do
    update_at_path(query, path, fn group ->
      conditions = Map.get(group, "conditions", [])

      updated_conditions =
        List.update_at(conditions, index, fn condition ->
          update_fn.(condition)
        end)

      Map.put(group, "conditions", updated_conditions)
    end)
  end

  # Update data at a specific path in the query structure
  defp update_at_path(query, "", update_fn) do
    # Empty path means root
    update_fn.(query)
  end

  defp update_at_path(query, path, update_fn) do
    parts = String.split(path, ".")
    do_update_at_path(query, parts, update_fn)
  end

  defp do_update_at_path(data, [], update_fn) do
    update_fn.(data)
  end

  defp do_update_at_path(data, ["groups", idx_str | rest], update_fn) do
    idx = String.to_integer(idx_str)
    groups = Map.get(data, "groups", [])

    updated_groups =
      List.update_at(groups, idx, fn group ->
        do_update_at_path(group, rest, update_fn)
      end)

    Map.put(data, "groups", updated_groups)
  end

  @doc """
  The operator a freshly-switched condition row gets for `field` in the HTTP
  exchange catalogue. See `default_operator_for_field/2`.
  """
  def default_operator_for_field(field),
    do: default_operator_for_field(field, Fields.HttpExchange)

  @doc """
  The operator a freshly-switched condition row gets: the first one the
  catalogue lists for `field`, `"contains"` for a field it does not know.
  """
  def default_operator_for_field(field, catalogue) do
    fields = catalogue.supported_fields()
    field_config = Map.get(fields, field, %{})
    operators = Map.get(field_config, :operators, [:contains])
    operators |> List.first() |> to_string()
  end

  defp generate_condition_id do
    :erlang.unique_integer([:positive]) |> to_string()
  end
end
