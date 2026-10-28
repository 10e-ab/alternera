defmodule AlterneraProxy.Plugins.Script.Omit do
  @moduledoc """
  What a Script leaves out of the JSON it writes: nulls and, after them,
  empty objects and arrays. `json.encode(value, {omit_nulls = "objects",
  omit_empty = true})` in a Full body script, and the same two keys on a
  Stream script's `stream { … }` line for everything `each`, `head` and
  `tail` return (`Script.Lua`).

    * `omit_nulls`: where a null is dropped: `"none"` (as when absent)
      nowhere, `"objects"` as an object's value (the key goes),
      `"arrays"` as an array's element, `"all"` both. A starter
      writes `"none"`, so the setting is in view.
    * `omit_empty = true` also drops an object or array that is empty,
      after the nulls are gone, from the innermost out: `{"error":
      {"type": null}}` with both settings becomes `{}`. One that was empty
      to begin with goes too.

  The value itself is never dropped, only what is inside it: an object
  left empty at the top stays `{}`. `prune_frame/3` keeps the objects on
  the way to a stream's array, which the array goes in.
  """

  alias Jason.OrderedObject

  @nulls ~w(objects arrays all)
  @values ["none" | @nulls]

  @type t :: %{nulls: nil | :objects | :arrays | :all, empty: boolean()}

  @doc "Nothing omitted."
  @spec none() :: t()
  def none, do: %{nulls: nil, empty: false}

  @doc """
  The settings from `omit_nulls` (nil or one of #{Enum.join(@values, ", ")})
  and `omit_empty` (a boolean or nil): `{:ok, omit}` or `{:error, message}`.
  """
  @spec parse(term(), term()) :: {:ok, t()} | {:error, String.t()}
  def parse(nulls, empty) do
    with {:ok, nulls} <- nulls(nulls),
         {:ok, empty} <- empty(empty),
         do: {:ok, %{nulls: nulls, empty: empty}}
  end

  defp nulls(nil), do: {:ok, nil}
  defp nulls("none"), do: {:ok, nil}
  defp nulls(value) when value in @nulls, do: {:ok, String.to_existing_atom(value)}

  defp nulls(other),
    do:
      {:error,
       "omit_nulls must be \"none\", \"objects\", \"arrays\" or \"all\", got #{inspect(other, limit: 3)}"}

  defp empty(nil), do: {:ok, false}
  defp empty(value) when is_boolean(value), do: {:ok, value}

  defp empty(other),
    do: {:error, "omit_empty must be true or false, got #{inspect(other, limit: 3)}"}

  @doc "Whether the settings leave anything out."
  @spec any?(t()) :: boolean()
  def any?(%{nulls: nil, empty: false}), do: false
  def any?(_omit), do: true

  @doc "`value` (JSON terms, objects as `Jason.OrderedObject`) with what `omit` drops left out."
  @spec prune(term(), t()) :: term()
  def prune(value, %{nulls: nil, empty: false}), do: value
  def prune(value, omit), do: walk(value, omit)

  @doc """
  `prune/2` for what a Stream script's `head` or `tail` returns: the
  objects on the way to the array at `path` (the array's own key left
  out) are kept, empty or not, since the array goes inside them; what is
  around them is pruned as `prune/2` prunes it.
  """
  @spec prune_frame(term(), [String.t(), ...], t()) :: term()
  def prune_frame(value, _path, %{nulls: nil, empty: false}), do: value

  def prune_frame(%OrderedObject{values: pairs} = object, [key | rest], omit) when rest != [] do
    pairs =
      Enum.flat_map(pairs, fn
        # The path's key stays whatever it holds: a value that is not an
        # object is `JsonPathSeek`'s to refuse, by its own name.
        {^key, inner} -> [{key, prune_frame(inner, rest, omit)}]
        {k, value} -> keep({k, walk(value, omit)}, :key, omit)
      end)

    %{object | values: pairs}
  end

  def prune_frame(value, _path, omit), do: walk(value, omit)

  @doc """
  Whether `omit` drops `value` as an array element: a null under
  `"arrays"` or `"all"`, an empty object or array under `omit_empty`.
  `value` is not walked; prune it first.
  """
  @spec drop_element?(term(), t()) :: boolean()
  def drop_element?(value, omit), do: drop?(value, :element, omit)

  defp walk(%OrderedObject{values: pairs} = object, omit) do
    %{
      object
      | values: Enum.flat_map(pairs, fn {k, v} -> keep({k, walk(v, omit)}, :key, omit) end)
    }
  end

  defp walk(list, omit) when is_list(list),
    do: Enum.flat_map(list, fn v -> keep(walk(v, omit), :element, omit) end)

  defp walk(value, _omit), do: value

  defp keep(entry, place, omit) do
    value = if place == :key, do: elem(entry, 1), else: entry
    if drop?(value, place, omit), do: [], else: [entry]
  end

  defp drop?(nil, :key, %{nulls: nulls}), do: nulls in [:objects, :all]
  defp drop?(nil, :element, %{nulls: nulls}), do: nulls in [:arrays, :all]
  defp drop?(%OrderedObject{values: []}, _place, %{empty: empty}), do: empty
  defp drop?([], _place, %{empty: empty}), do: empty
  defp drop?(_value, _place, _omit), do: false
end
