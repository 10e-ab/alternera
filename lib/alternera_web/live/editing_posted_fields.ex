defmodule AlterneraWeb.EditingPostedFields do
  @moduledoc """
  Which posted form fields an editor in an editing session takes (the
  pipeline editor and the tests editor, feature 055). Pure.

  A form posts every field on every change and on Save. A field another
  participant changed while it had the focus on this page still holds the old
  text (LiveView never patches a focused input's value), so taking every
  posted field would write that old text back over the other's change.

    * A change event takes only the field its `_target` names; one without
      a `_target` (a test helper's) takes them all.
    * A Save takes every posted field but those another participant set after
      this page last changed them (`stale`), unless this page's user is in
      that field now (`focus`, `{"meta", field}`): a field typed into
      without a change event of its own is the one with the focus.

  The other half is the page: `EditingFocus` puts another participant's value
  into a focused field its user has not typed in (`editing:field-value`).
  """

  @doc "The posted fields `event` may take; see the moduledoc."
  @spec take(map(), :change | :save, keyword()) :: map()
  def take(params, :change, opts) do
    case Keyword.get(opts, :target) do
      [_form, field | _rest] -> Map.take(params, [field])
      _ -> params
    end
  end

  def take(params, :save, opts) do
    stale = Keyword.get(opts, :stale) || MapSet.new()

    focused =
      case Keyword.get(opts, :focus) do
        {"meta", field} -> field
        _ -> nil
      end

    Map.reject(params, fn {field, _value} ->
      MapSet.member?(stale, field) and field != focused
    end)
  end

  @doc "A value as a text or number control shows it, or `:error` for any other."
  @spec text(term()) :: {:ok, String.t()} | :error
  def text(nil), do: {:ok, ""}
  def text(value) when is_binary(value), do: {:ok, value}
  def text(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  def text(_value), do: :error

  @doc """
  The values for `editing:field-value` with `dom_prefix` before each DOM
  id they name: the ids of an editor drawn in another pane of the Workbench
  (`Workbench.dom_prefix/1`). A value named by its node and field, not an
  id, is found inside the hook's own form and stays as it is.
  """
  @spec prefix_ids([map()], String.t()) :: [map()]
  def prefix_ids(values, ""), do: values

  def prefix_ids(values, dom_prefix) do
    Enum.map(values, fn
      %{id: id} = value when is_binary(id) -> %{value | id: dom_prefix <> id}
      value -> value
    end)
  end

  @doc """
  One `editing:field-value` entry, `[]` when the value did not change or a
  control could not show it.
  """
  @spec change(String.t(), String.t(), non_neg_integer(), term(), term()) :: [map()]
  def change(node, field, input, from, to) do
    with {:ok, from} <- text(from),
         {:ok, to} <- text(to),
         true <- from != to do
      [%{node: node, field: field, input: input, from: from, to: to}]
    else
      _ -> []
    end
  end

  @doc """
  `editing:field-value` entries for the conditions another participant's
  operations changed (`set_condition`, `replace_condition`), addressed by
  the input's DOM id (`<prefix><key>-<field>`, `ConditionEditor.rows/1`):
  a condition's inputs differ by its type. `key_of` maps an editing id
  (`"_eid"`) to the key the condition editor shows it under (`keys_by_eid/1`).
  """
  @spec condition_values(term(), term(), [map()], %{String.t() => String.t()}, String.t()) ::
          [map()]
  def condition_values(before, after_ops, ops, key_of, prefix) do
    ops
    |> Enum.filter(&(&1["type"] in ["set_condition", "replace_condition"]))
    |> Enum.map(& &1["id"])
    |> Enum.uniq()
    |> Enum.flat_map(fn eid ->
      with key when is_binary(key) <- Map.get(key_of, eid),
           %{} = from <- find_eid(before, eid),
           %{} = to <- find_eid(after_ops, eid) do
        fields = Enum.uniq(Map.keys(from) ++ Map.keys(to)) -- ["_eid", "_key"]

        for field <- fields,
            value <- change(nil, nil, 0, from[field], to[field]),
            do: Map.put(value, :id, "#{prefix}#{key}-#{field}")
      else
        _ -> []
      end
    end)
  end

  @doc "Editing id → key, for every `key => %{\"_eid\" => eid}` pair anywhere in `term`."
  @spec keys_by_eid(term()) :: %{String.t() => String.t()}
  def keys_by_eid(term), do: collect_keys(term, %{})

  defp collect_keys(%{} = map, acc) when not is_struct(map) do
    Enum.reduce(map, acc, fn
      {key, %{"_eid" => eid} = value}, acc when is_binary(eid) ->
        collect_keys(value, Map.put(acc, eid, to_string(key)))

      {_key, value}, acc ->
        collect_keys(value, acc)
    end)
  end

  defp collect_keys(%{} = struct, acc), do: collect_keys(Map.from_struct(struct), acc)
  defp collect_keys(list, acc) when is_list(list), do: Enum.reduce(list, acc, &collect_keys/2)
  defp collect_keys(_value, acc), do: acc

  # The map whose `"_eid"` is `eid`, anywhere in a document.
  defp find_eid(%{"_eid" => eid} = map, eid), do: map

  defp find_eid(%{} = map, eid) when not is_struct(map),
    do: Enum.find_value(map, fn {_key, value} -> find_eid(value, eid) end)

  defp find_eid(list, eid) when is_list(list), do: Enum.find_value(list, &find_eid(&1, eid))
  defp find_eid(_value, _eid), do: nil
end
