defmodule AlterneraProxyWeb.ResourcesLive.Tree do
  @moduledoc """
  The tree view of `AlterneraProxyWeb.ResourcesLive`: the records of the
  search, grouped by one or more columns in turn (`Grid` state
  `group_by`), as the Search page's tree groups exchanges.

  The tree reads at most `limit/0` records, in the list's sort, and groups
  them in memory: a group's value is its cell's text (a reference by the
  target's lookup key), groups sort by their value (a number by size, a
  date in time, anything else by its text) with the empty value last, and
  the records inside a group keep the list's sort. A group's
  path joins the values above it, so a group stays open while the records
  under it change.
  """

  alias AlterneraProxyWeb.ResourcesLive.Grid

  @limit 1000
  @empty "(empty)"
  @separator <<31>>

  @typedoc "A group of the tree."
  @type group :: %{
          path: String.t(),
          field: atom(),
          label: String.t(),
          value: String.t(),
          count: non_neg_integer(),
          groups: [group()],
          records: [struct()]
        }

  @doc "The most records the tree reads."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc "The text a group shows for an empty value."
  @spec empty() :: String.t()
  def empty, do: @empty

  @doc """
  `records` grouped by `fields` (attributes, in order), each group's value
  the cell text `Grid.cell/3` gives with `ref_labels`. With no fields the
  tree is one level of records: `{[], records}`.
  """
  @spec build([struct()], [atom()], map()) :: {[group()], [struct()]}
  def build(records, [], _ref_labels), do: {[], records}
  def build(records, fields, ref_labels), do: {groups(records, fields, ref_labels, ""), []}

  defp groups(_records, [], _ref_labels, _parent), do: []

  defp groups(records, [field | rest], ref_labels, parent) do
    records
    |> Enum.group_by(&value(&1, field, ref_labels))
    |> Enum.sort_by(fn {value, [first | _]} ->
      {value == @empty, order(Map.get(first, field), value)}
    end)
    |> Enum.map(fn {value, members} ->
      path = if parent == "", do: value, else: parent <> @separator <> value

      %{
        path: path,
        field: field,
        label: Grid.heading(field),
        value: value,
        count: length(members),
        groups: groups(members, rest, ref_labels, path),
        records: if(rest == [], do: members, else: [])
      }
    end)
  end

  defp value(record, field, ref_labels) do
    case Grid.cell(record, field, ref_labels) do
      "" -> @empty
      text -> text
    end
  end

  # What a group sorts by: a number by its size, a date or a time in time,
  # anything else (a reference among them, by its key) by its text, case
  # aside. The values of one column are of one type, so they compare alike.
  defp order(%Decimal{} = value, _text), do: {0, Decimal.to_float(value)}
  defp order(value, _text) when is_number(value), do: {0, value}
  defp order(%DateTime{} = value, _text), do: {0, DateTime.to_unix(value, :microsecond)}

  defp order(%NaiveDateTime{} = value, _text),
    do: {0, value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:microsecond)}

  defp order(%Date{} = value, _text), do: {0, Date.to_gregorian_days(value)}
  defp order(%Time{} = value, _text), do: {0, Time.to_iso8601(value)}
  defp order(_value, text), do: {1, String.downcase(text)}

  @doc "Every group's path, for Expand all."
  @spec paths([group()]) :: [String.t()]
  def paths(groups), do: Enum.flat_map(groups, &[&1.path | paths(&1.groups)])

  @doc "A DOM id part for a group's path."
  @spec dom(String.t()) :: String.t()
  def dom(path), do: path |> :erlang.phash2() |> Integer.to_string(36)
end
