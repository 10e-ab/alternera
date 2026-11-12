defmodule AlterneraProxyWeb.Components.AssertionBuilder.Tree do
  @moduledoc """
  The changes `AlterneraProxyWeb.Components.AssertionBuilder`'s events make
  to the assertion tree it draws, as plain functions over the group map
  (`%{"combinator", "not", "enabled", "assertions", "groups"}`), for a host
  that keeps the tree itself (the pipeline test editor,
  `Workbench.PipelineTestEditorItem`). They do what the test editor's own
  handlers do (`TestsLive.Editor`), without its request/response split and
  without the recorded exchange it fills new rows from.

  A path is the builder's: `""` for the root, `"groups.0"`, then
  `"groups.0.groups.1"`. A select's event carries its path and index in
  its field name (`"assertion_type_<path>_<index>"`, `field/2`).
  """

  @doc "An empty group, as the builder adds one."
  @spec new_group() :: map()
  def new_group,
    do: %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "assertions" => [],
      "groups" => []
    }

  @doc """
  The path and index an encoded field name carries, after `prefix`
  (`"assertion_type_"`): `{path, index}`, or `:error`.
  """
  @spec field(map(), String.t()) :: {:ok, String.t(), non_neg_integer(), term()} | :error
  def field(params, prefix) do
    with name when is_binary(name) <-
           Enum.find(Map.keys(params), &String.starts_with?(&1, prefix)),
         rest = String.replace_prefix(name, prefix, ""),
         {index_text, path_parts} <- List.pop_at(String.split(rest, "_"), -1),
         {:ok, index} <- index(index_text) do
      {:ok, Enum.join(path_parts, "_"), index, params[name]}
    else
      _none -> :error
    end
  end

  @doc "A row's index as an event sends it, or `:error`."
  @spec index(term()) :: {:ok, non_neg_integer()} | :error
  def index(index) when is_integer(index) and index >= 0, do: {:ok, index}

  def index(text) when is_binary(text) do
    case Integer.parse(text) do
      {index, ""} when index >= 0 -> {:ok, index}
      _other -> :error
    end
  end

  def index(_other), do: :error

  @doc "The group at `path`; an empty one where nothing is."
  @spec get(map(), String.t()) :: map()
  def get(tree, ""), do: tree

  def get(tree, path) do
    path
    |> String.split(".")
    |> Enum.reduce(tree, fn
      "groups", acc ->
        acc

      segment, acc ->
        case index(segment) do
          {:ok, index} -> acc |> Map.get("groups", []) |> Enum.at(index, %{})
          :error -> %{}
        end
    end)
  end

  @doc "`tree` with the group at `path` replaced by `group`."
  @spec put(map(), String.t(), map()) :: map()
  def put(_tree, "", group), do: group
  def put(tree, path, group), do: do_put(tree, String.split(path, "."), group)

  defp do_put(_current, [], group), do: group

  defp do_put(current, ["groups", index_text | rest], group) do
    case index(index_text) do
      {:ok, index} ->
        groups = Map.get(current, "groups", [])

        if index < length(groups) do
          nested = do_put(Enum.at(groups, index), rest, group)
          Map.put(current, "groups", List.replace_at(groups, index, nested))
        else
          current
        end

      :error ->
        current
    end
  end

  defp do_put(current, _malformed, _group), do: current

  @doc "`tree` with `fun` applied to the group at `path`."
  @spec update_group(map(), String.t(), (map() -> map())) :: map()
  def update_group(tree, path, fun), do: put(tree, path, fun.(get(tree, path)))

  @doc "`tree` with `assertion` added at the end of the group at `path`."
  @spec add_assertion(map(), String.t(), map()) :: map()
  def add_assertion(tree, path, assertion) do
    update_group(tree, path, fn group ->
      group
      |> complete()
      |> Map.update!("assertions", &(&1 ++ [assertion]))
    end)
  end

  @doc "`tree` without the `index`th assertion of the group at `path`."
  @spec remove_assertion(map(), String.t(), non_neg_integer()) :: map()
  def remove_assertion(tree, path, index) do
    update_group(tree, path, fn group ->
      Map.put(group, "assertions", List.delete_at(Map.get(group, "assertions", []), index))
    end)
  end

  @doc "`tree` with `fun` applied to the `index`th assertion of the group at `path`."
  @spec update_assertion(map(), String.t(), non_neg_integer(), (map() -> map())) :: map()
  def update_assertion(tree, path, index, fun) do
    update_group(tree, path, fn group ->
      assertions = Map.get(group, "assertions", [])

      case Enum.at(assertions, index) do
        nil ->
          group

        assertion ->
          Map.put(group, "assertions", List.replace_at(assertions, index, fun.(assertion)))
      end
    end)
  end

  @doc "`tree` with an empty group added under the group at `path`."
  @spec add_group(map(), String.t()) :: map()
  def add_group(tree, path) do
    update_group(tree, path, fn group ->
      group
      |> complete()
      |> Map.update!("groups", &(&1 ++ [new_group()]))
    end)
  end

  @doc "`tree` without the group at `path` (never the root)."
  @spec remove_group(map(), String.t()) :: map()
  def remove_group(tree, path) do
    case parent(path) do
      {parent_path, index} ->
        update_group(tree, parent_path, fn group ->
          Map.put(group, "groups", List.delete_at(Map.get(group, "groups", []), index))
        end)

      nil ->
        tree
    end
  end

  @doc "The parent's path and the group's index in it, nil for the root."
  @spec parent(String.t()) :: {String.t(), non_neg_integer()} | nil
  def parent(path) do
    case path |> String.split(".") |> Enum.reverse() do
      [index_text, "groups" | rest] ->
        case index(index_text) do
          {:ok, index} -> {rest |> Enum.reverse() |> Enum.join("."), index}
          :error -> nil
        end

      _root ->
        nil
    end
  end

  @doc "`tree` with the group at `path` switched between AND and OR."
  @spec toggle_combinator(map(), String.t()) :: map()
  def toggle_combinator(tree, path) do
    update_group(tree, path, fn group ->
      Map.put(group, "combinator", if(group["combinator"] == "or", do: "and", else: "or"))
    end)
  end

  @doc ~s{`tree` with the group at `path`'s `flag` (`"not"`, `"enabled"`) flipped.}
  @spec toggle_group(map(), String.t(), String.t()) :: map()
  def toggle_group(tree, path, flag) do
    default = flag == "enabled"
    update_group(tree, path, &Map.put(&1, flag, !Map.get(&1, flag, default)))
  end

  @doc ~s{`tree` with an assertion's boolean `flag` (`"enabled"`, `"normalize_json"`) flipped.}
  @spec toggle_assertion(map(), String.t(), non_neg_integer(), String.t()) :: map()
  def toggle_assertion(tree, path, index, flag) do
    default = flag == "enabled"
    update_assertion(tree, path, index, &Map.put(&1, flag, !Map.get(&1, flag, default)))
  end

  @doc """
  `tree` with an assertion's type changed to `type`: its operator the
  type's first (`AssertionBuilder.get_operators_for_type/1`), its value and
  its name emptied, as the test editor does without an exchange to fill
  them from.
  """
  @spec set_type(map(), String.t(), non_neg_integer(), String.t()) :: map()
  def set_type(tree, path, index, type) do
    {operator, value} = defaults(type)
    name_key = if type == "request_query", do: "param_name", else: "header_name"
    stale_key = if name_key == "header_name", do: "param_name", else: "header_name"

    update_assertion(tree, path, index, fn assertion ->
      assertion
      |> Map.merge(%{"type" => type, "operator" => operator, "value" => value, name_key => ""})
      |> Map.delete(stale_key)
    end)
  end

  defp defaults("response_time"), do: {"less_than", 500}
  defp defaults("status_code"), do: {"equals", "200"}
  defp defaults("request_method"), do: {"equals", "GET"}
  defp defaults("call_outcome"), do: {"equals", "returned"}
  defp defaults(_type), do: {"equals", ""}

  @doc """
  `tree` with an assertion's operator changed. To JSONPath equals, the
  value is kept aside and emptied; away from it, the value kept aside comes
  back.
  """
  @spec set_operator(map(), String.t(), non_neg_integer(), String.t()) :: map()
  def set_operator(tree, path, index, operator) do
    update_assertion(tree, path, index, fn assertion ->
      cond do
        operator == "json_path_equals" ->
          Map.merge(assertion, %{
            "operator" => operator,
            "path" => "",
            "_value_backup" => assertion["value"],
            "value" => ""
          })

        assertion["operator"] == "json_path_equals" ->
          assertion
          |> Map.merge(%{"operator" => operator, "value" => assertion["_value_backup"] || ""})
          |> Map.drop(["path", "_value_backup"])

        true ->
          Map.put(assertion, "operator", operator)
      end
    end)
  end

  @doc """
  `tree` with an assertion's value set from what its input sent: `value`,
  and for a status range `params`' `"min"` and `"max"`. A status code is a
  number, a list of them for one of; a number that does not parse is kept
  as typed rather than dropped.
  """
  @spec set_value(map(), String.t(), non_neg_integer(), term(), map()) :: map()
  def set_value(tree, path, index, value, params \\ %{}) do
    update_assertion(tree, path, index, &Map.put(&1, "value", parse_value(&1, value, params)))
  end

  defp parse_value(%{"type" => "status_code", "operator" => "in_range"}, _value, params),
    do: [int(params["min"] || "200"), int(params["max"] || "299")]

  defp parse_value(%{"type" => "status_code", "operator" => "one_of"}, value, _params) do
    (value || "")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&int/1)
  end

  defp parse_value(%{"type" => type}, value, _params)
       when type in ["response_time", "status_code"],
       do: int(value || "0")

  defp parse_value(_assertion, value, _params), do: value || ""

  defp int(value) when is_integer(value), do: value

  defp int(text) when is_binary(text) do
    case Integer.parse(String.trim(text)) do
      {int, ""} -> int
      _other -> text
    end
  end

  defp int(other), do: other

  @doc ~s{`tree` with an assertion's text field `key` (`"header_name"`, `"description"`, …) set.}
  @spec set_field(map(), String.t(), non_neg_integer(), String.t(), term()) :: map()
  def set_field(tree, path, index, key, value),
    do: update_assertion(tree, path, index, &Map.put(&1, key, value))

  @doc "`tree` with an assertion's JSON schema set: parsed when it is JSON, else as typed."
  @spec set_schema(map(), String.t(), non_neg_integer(), String.t()) :: map()
  def set_schema(tree, path, index, text) do
    schema =
      case Jason.decode(text || "") do
        {:ok, parsed} -> parsed
        {:error, _invalid} -> text
      end

    set_field(tree, path, index, "schema", schema)
  end

  @doc "A new assertion of `type`, enabled, with the type's defaults."
  @spec new_assertion(String.t()) :: map()
  def new_assertion(type) do
    {operator, value} = defaults(type)

    %{
      "id" => Ecto.UUID.generate(),
      "type" => type,
      "operator" => operator,
      "value" => value,
      "enabled" => true,
      "description" => ""
    }
  end

  # A group as the builder needs it whole.
  defp complete(group) do
    group
    |> Map.put_new("combinator", "and")
    |> Map.put_new("not", false)
    |> Map.put_new("enabled", true)
    |> Map.put_new("assertions", [])
    |> Map.put_new("groups", [])
  end
end
