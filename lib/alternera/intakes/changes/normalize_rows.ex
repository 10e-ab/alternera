defmodule Alternera.Intakes.Changes.NormalizeRows do
  @moduledoc """
  Keeps a request's `systems`, `flows` and `data_rows` to their own keys,
  all strings, trimmed, and refuses a system role that is not one of
  `roles/0` or a row without its main column (a system's `id`, a flow's
  `name`, a data row's `what`).

  A flow's `from` and `to` are lists of system ids (a single id is taken
  as a list of one; blanks and repeats go). Left out, they mean every
  sender and every system on the far side, as a flow written before them;
  an empty list means none: the flow starts or ends in Alternera itself.
  `comes_through` and `goes_through` are one system id each, a system in
  between on the way in (between the sender and Alternera) and on the way
  out (between Alternera and the receiver). None of them is checked
  against the request's systems: a system taken out of the request and
  put back finds its lines again, and the picture draws only the ones
  present (`Alternera.Intakes.FlowPath`).
  """

  use Ash.Resource.Change

  @roles ~w(sends receives looked_up between other)
  @keys %{
    systems: {~w(id role), "id"},
    flows: {~w(starts_when name does pipeline_id from comes_through goes_through to), "name"},
    data_rows: {~w(what from to sensitivity note), "what"}
  }

  # The keys that hold lists of ids, per field.
  @lists %{flows: ~w(from to)}

  # A row may come with atom keys too; these are made here, at compile
  # time, so reading one never depends on the atom existing already.
  @atoms for {_field, {keys, _main}} <- @keys,
             key <- keys,
             into: %{},
             do: {key, String.to_atom(key)}

  @doc "The roles a system plays in a request."
  def roles, do: @roles

  @impl true
  def change(changeset, _opts, _context) do
    Enum.reduce(@keys, changeset, fn {field, {keys, main}}, changeset ->
      if Ash.Changeset.changing_attribute?(changeset, field) do
        lists = Map.get(@lists, field, [])

        rows =
          changeset
          |> Ash.Changeset.get_attribute(field)
          |> List.wrap()
          |> Enum.map(&row(&1, keys, lists))
          |> Enum.reject(&(Map.get(&1, main, "") == ""))

        case Enum.find(rows, &(field == :systems and &1["role"] not in [nil | @roles])) do
          nil ->
            Ash.Changeset.force_change_attribute(changeset, field, rows)

          bad ->
            Ash.Changeset.add_error(changeset,
              field: :systems,
              message: "role %{role} is not one of #{Enum.join(@roles, ", ")}",
              vars: [role: bad["role"]]
            )
        end
      else
        changeset
      end
    end)
  end

  defp row(row, keys, lists) when is_map(row) do
    for key <- keys,
        value = row[key] || row[Map.fetch!(@atoms, key)],
        value = clean(value, key in lists),
        value not in [nil, ""],
        into: %{},
        do: {key, value}
  end

  defp row(_row, _keys, _lists), do: %{}

  defp clean(value, false) when is_binary(value), do: String.trim(value)
  # One id is a list of one; a blank is left out (every system).
  defp clean(value, true) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> [id]
    end
  end

  # An empty list stays (none: Alternera itself); a list of blanks alone is
  # left out, as a blank is.
  defp clean([], true), do: []

  defp clean(values, true) when is_list(values) do
    case values
         |> Enum.filter(&is_binary/1)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
         |> Enum.uniq() do
      [] -> nil
      ids -> ids
    end
  end

  defp clean(_value, _list?), do: nil
end
