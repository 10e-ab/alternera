defmodule Alternera.Search.QueryValidator do
  @moduledoc """
  The strict check a query tree passes before it is SAVED from outside the
  Search page (the MCP saved-search tools), and the normalisation that makes
  the stored row identical to a page save.

  `Alternera.Search.QueryBuilder.validate_query/2` is the page's lax
  check and stays as it is: it looks at the root combinator and the root
  conditions' field names only, because it also guards trees that arrive
  through a URL or that were saved years ago, and those must still load. It
  does not recurse into groups, does not ask whether the operator is one the
  field takes and never looks at the value, and a catalogue's
  `apply_condition/5` returns the query unchanged for what it does not
  handle, so a wrong operator matches EVERYTHING instead of failing. A page
  user sees the operator list and the pickers; a client writing JSON does
  not, so this module refuses what the pickers could not produce.

  `validate/2` checks, at every depth:

    * a group: an object with only `combinator` (required, `"and"` or
      `"or"`), `not` and `enabled` (booleans), `conditions` and `groups`
      (lists);
    * a condition: an object with only `field`, `operator`, `value`,
      `enabled` and `id`; the field one of the catalogue's
      `supported_fields/0` (not the retired aliases `valid_field?/1` still
      accepts), the operator one of THAT field's `:operators`, and a value of
      the shape the field's type takes (`value_shape/2`).

  Groups nest at most `max_depth/0` levels below the root: the tree comes
  from a client, and every walk over it (this one, the builder's, the
  tools' condition counts) recurses once per level.

  Every problem is returned, each with its path (`groups.0.conditions.1`),
  so one round trip is enough to fix a tree.

  On success the tree comes back as the page stores it: every group has
  `combinator`, `not`, `enabled`, `conditions` and `groups`; every condition
  has `enabled` and a fresh `id`; integer values and `in` lists are the
  strings the pickers write (`"200"`, `"200,404"`). Only long keys are
  accepted, not the abbreviated ones of `QueryEncoder`.
  """

  alias Alternera.Search.QueryHelper

  @group_keys ~w(combinator not enabled conditions groups)
  @condition_keys ~w(field operator value enabled id)
  @list_operators ["in", "not_in"]
  @max_depth 8
  @max_conditions 100

  @doc "How many levels of groups may nest below the root group."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "How many conditions a query may have in all its groups together."
  @spec max_conditions() :: pos_integer()
  def max_conditions, do: @max_conditions

  @doc """
  Validates `query` against `catalogue` (a `Alternera.Search.FieldCatalogue`)
  and returns it normalised, or every error found.
  """
  @spec validate(term(), module()) :: {:ok, map()} | {:error, [String.t()]}
  def validate(query, catalogue) do
    fields = catalogue.supported_fields()

    with {normalised, []} <- validate_group(stringify(query), "", fields, 0),
         :ok <- check_size(normalised) do
      {:ok, normalised}
    else
      {:error, message} -> {:error, [message]}
      {_normalised, errors} -> {:error, Enum.reverse(errors)}
    end
  end

  @doc """
  Whether `query` has at most `max_conditions/0` conditions, those switched
  off included. Takes any tree, checked or not.
  """
  @spec check_size(map()) :: :ok | {:error, String.t()}
  def check_size(query) do
    case count_conditions(query) do
      count when count <= @max_conditions ->
        :ok

      count ->
        {:error,
         "the query has #{count} conditions, more than the #{@max_conditions} it may have"}
    end
  end

  defp count_conditions(%{} = group) do
    length(List.wrap(group["conditions"])) +
      (group["groups"] |> List.wrap() |> Enum.sum_by(&count_conditions/1))
  end

  defp count_conditions(_not_a_group), do: 0

  @doc """
  What `describe_search_fields` tells a client about the value of one
  condition: its type and operator decide the shape.
  """
  @spec value_shape(atom(), String.t()) :: String.t()
  def value_shape(type, operator)

  def value_shape(:json, op) when op in ["eq", "not_eq"],
    do:
      ~s(an object {"key": "<name>", "value": "<value>"}; either may be "" to match on the other alone)

  def value_shape(type, _op) when type in [:string, :text, :json], do: "a string"

  def value_shape(:integer, op) when op in @list_operators,
    do: ~s(whole numbers, comma-separated in one string: "200,404")

  def value_shape(:integer, _op), do: ~s(a whole number, as a number or a string: 200 or "200")

  def value_shape(:enum, op) when op in @list_operators,
    do: ~s(one or more of the field's values, comma-separated in one string: "a,b")

  def value_shape(:enum, _op), do: "one of the field's values"
  def value_shape(:boolean, _op), do: ~s(true or false)
  def value_shape(_type, _op), do: "a string"

  # -- groups --

  defp validate_group(group, path, _fields, _depth) when not is_map(group),
    do: {group, [error(path, "must be an object with combinator, conditions and groups")]}

  defp validate_group(group, path, _fields, depth) when depth > @max_depth,
    do: {group, [error(path, "groups nest more than #{@max_depth} levels deep")]}

  defp validate_group(group, path, fields, depth) do
    errors = unknown_keys(group, @group_keys, path)

    {combinator, errors} =
      case Map.fetch(group, "combinator") do
        {:ok, c} when c in ["and", "or"] ->
          {c, errors}

        {:ok, other} ->
          {nil,
           [error(path, ~s(combinator must be "and" or "or", got #{inspect(other)})) | errors]}

        :error ->
          {nil, [error(path, "combinator is required (\"and\" or \"or\")") | errors]}
      end

    {negated, errors} = boolean(group, "not", path, errors)
    {enabled, errors} = boolean(group, "enabled", path, errors)

    {conditions, errors} =
      list_of(group, "conditions", path, errors, fn condition, condition_path, acc ->
        {normalised, condition_errors} = validate_condition(condition, condition_path, fields)
        {normalised, condition_errors ++ acc}
      end)

    {groups, errors} =
      list_of(group, "groups", path, errors, fn nested, nested_path, acc ->
        {normalised, nested_errors} = validate_group(nested, nested_path, fields, depth + 1)
        {normalised, nested_errors ++ acc}
      end)

    normalised = %{
      "combinator" => combinator,
      "not" => negated,
      "enabled" => enabled,
      "conditions" => conditions,
      "groups" => groups
    }

    {normalised, errors}
  end

  # `key` absent: the page's default. Present: a boolean or an error.
  defp boolean(map, key, path, errors) do
    case Map.fetch(map, key) do
      {:ok, value} when is_boolean(value) ->
        {value, errors}

      {:ok, other} ->
        {key == "enabled",
         [error(path, "#{key} must be true or false, got #{inspect(other)}") | errors]}

      :error ->
        {key == "enabled", errors}
    end
  end

  # Runs `fun` on every element of the list under `key` with its path;
  # absent is the empty list. Errors are collected newest-first throughout
  # and reversed once in `validate/2`.
  defp list_of(map, key, path, errors, fun) do
    case Map.fetch(map, key) do
      :error ->
        {[], errors}

      {:ok, list} when is_list(list) ->
        list
        |> Enum.with_index()
        |> Enum.reduce({[], errors}, fn {element, index}, {acc, errs} ->
          {normalised, errs} = fun.(element, join(path, "#{key}.#{index}"), errs)
          {[normalised | acc], errs}
        end)
        |> then(fn {acc, errs} -> {Enum.reverse(acc), errs} end)

      {:ok, other} ->
        {[], [error(path, "#{key} must be a list, got #{inspect(other)}") | errors]}
    end
  end

  # -- conditions --

  defp validate_condition(condition, path, _fields) when not is_map(condition),
    do: {condition, [error(path, "must be an object with field, operator and value")]}

  defp validate_condition(condition, path, fields) do
    errors = unknown_keys(condition, @condition_keys, path)
    {enabled, errors} = boolean(condition, "enabled", path, errors)

    {field, config, errors} = check_field(condition, path, fields, errors)
    {operator, errors} = check_operator(condition, path, field, config, errors)
    {value, errors} = check_value(condition, path, field, config, operator, errors)

    normalised = %{
      "field" => field,
      "operator" => operator,
      "value" => value,
      "enabled" => enabled,
      "id" => QueryHelper.generate_condition_id()
    }

    {normalised, errors}
  end

  defp check_field(condition, path, fields, errors) do
    case Map.get(condition, "field") do
      field when is_binary(field) and is_map_key(fields, field) ->
        {field, Map.fetch!(fields, field), errors}

      field when is_binary(field) and field != "" ->
        {field, nil,
         [error(path, "unknown field #{inspect(field)}; call describe_search_fields") | errors]}

      _ ->
        {nil, nil, [error(path, "field is required; call describe_search_fields") | errors]}
    end
  end

  defp check_operator(condition, path, field, config, errors) do
    operator = Map.get(condition, "operator")

    cond do
      not is_binary(operator) or operator == "" ->
        {nil, [error(path, "operator is required") | errors]}

      is_nil(config) ->
        {operator, errors}

      operator in operators(config) ->
        {operator, errors}

      true ->
        allowed = Enum.join(operators(config), ", ")

        {operator,
         [
           error(path, "operator #{inspect(operator)} is not valid for #{field} (use #{allowed})")
           | errors
         ]}
    end
  end

  defp operators(config), do: Enum.map(config.operators, &Atom.to_string/1)

  # Without a usable field or operator there is nothing to check the value
  # against; the error for that is already in the list.
  defp check_value(condition, _path, _field, nil, _operator, errors),
    do: {Map.get(condition, "value"), errors}

  defp check_value(condition, _path, _field, _config, nil, errors),
    do: {Map.get(condition, "value"), errors}

  defp check_value(condition, path, field, config, operator, errors) do
    value = Map.get(condition, "value")

    case normalise_value(config, operator, value) do
      {:ok, normalised} ->
        {normalised, errors}

      {:error, reason} ->
        shape = value_shape(config.type, operator)

        {value,
         [error(path, "value for #{field} #{operator}: #{reason} (expected #{shape})") | errors]}
    end
  end

  defp normalise_value(%{type: :json}, op, value) when op in ["eq", "not_eq"] do
    case value do
      %{} = map when map_size(map) > 0 -> json_pair(map)
      text when is_binary(text) -> {:ok, text}
      other -> {:error, "got #{inspect(other)}"}
    end
  end

  defp normalise_value(%{type: type}, _op, value) when type in [:string, :text, :json] do
    if is_binary(value), do: {:ok, value}, else: {:error, "got #{inspect(value)}"}
  end

  defp normalise_value(%{type: :integer}, op, value) when op in @list_operators do
    with {:ok, items} <- list_items(value),
         {:ok, ints} <- integers(items) do
      {:ok, Enum.map_join(ints, ",", &Integer.to_string/1)}
    end
  end

  defp normalise_value(%{type: :integer}, _op, value) do
    case integer(value) do
      {:ok, int} -> {:ok, Integer.to_string(int)}
      :error -> {:error, "got #{inspect(value)}"}
    end
  end

  defp normalise_value(%{type: :enum} = config, op, value) when op in @list_operators do
    with {:ok, items} <- list_items(value),
         {:ok, items} <- enum_members(config, items) do
      {:ok, Enum.join(items, ",")}
    end
  end

  defp normalise_value(%{type: :enum} = config, _op, value) when is_binary(value) do
    with {:ok, [item]} <- enum_members(config, [value]), do: {:ok, item}
  end

  defp normalise_value(%{type: :enum}, _op, value), do: {:error, "got #{inspect(value)}"}

  defp normalise_value(%{type: :boolean}, _op, value) when is_boolean(value), do: {:ok, value}

  defp normalise_value(%{type: :boolean}, _op, value) when value in ["true", "false"],
    do: {:ok, value == "true"}

  defp normalise_value(%{type: :boolean}, _op, value), do: {:error, "got #{inspect(value)}"}

  defp normalise_value(_config, _op, value) when is_binary(value), do: {:ok, value}
  defp normalise_value(_config, _op, value), do: {:error, "got #{inspect(value)}"}

  defp json_pair(map) do
    cond do
      not Enum.all?(Map.keys(map), &(&1 in ["key", "value"])) ->
        {:error, ~s(only "key" and "value" are allowed, got #{inspect(Map.keys(map))})}

      not Enum.all?(Map.values(map), &is_binary/1) ->
        {:error, ~s("key" and "value" must be strings)}

      map |> Map.values() |> Enum.all?(&(&1 == "")) ->
        {:error, ~s(give a "key", a "value" or both)}

      true ->
        {:ok, %{"key" => Map.get(map, "key", ""), "value" => Map.get(map, "value", "")}}
    end
  end

  # A list, or a comma-separated string, as `FieldOps.parse_list_value/1`
  # reads it; at least one item.
  defp list_items(value) when is_list(value), do: nonempty(value)

  defp list_items(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> nonempty()
  end

  defp list_items(value), do: {:error, "got #{inspect(value)}"}

  defp nonempty([]), do: {:error, "at least one value is needed"}
  defp nonempty(items), do: {:ok, items}

  defp integers(items) do
    items
    |> Enum.map(&integer/1)
    |> Enum.zip(items)
    |> Enum.find(fn {parsed, _item} -> parsed == :error end)
    |> case do
      nil -> {:ok, Enum.map(items, fn item -> elem(integer(item), 1) end)}
      {_, item} -> {:error, "#{inspect(item)} is not a whole number"}
    end
  end

  defp integer(value) when is_integer(value), do: {:ok, value}

  defp integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} -> {:ok, int}
      _ -> :error
    end
  end

  defp integer(_value), do: :error

  defp enum_members(%{values: allowed}, items) when is_list(allowed) do
    case Enum.find(items, &(not (is_binary(&1) and &1 in allowed))) do
      nil -> {:ok, items}
      bad -> {:error, "#{inspect(bad)} is not one of #{Enum.join(allowed, ", ")}"}
    end
  end

  defp enum_members(_config, items) do
    if Enum.all?(items, &is_binary/1), do: {:ok, items}, else: {:error, "values must be strings"}
  end

  # -- helpers --

  defp unknown_keys(map, allowed, path) do
    case map |> Map.keys() |> Enum.reject(&(&1 in allowed)) do
      [] ->
        []

      unknown ->
        [
          error(
            path,
            "unknown key#{if length(unknown) > 1, do: "s"} #{Enum.map_join(unknown, ", ", &inspect/1)} (allowed: #{Enum.join(allowed, ", ")})"
          )
        ]
    end
  end

  defp error("", message), do: "query: #{message}"
  defp error(path, message), do: "#{path}: #{message}"

  defp join("", segment), do: segment
  defp join(path, segment), do: "#{path}.#{segment}"

  # Atom keys (a caller inside the application) are the string keys of JSON.
  defp stringify(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
