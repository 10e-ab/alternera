defmodule Alternera.Intakes.Changes.NormalizeRows do
  @moduledoc """
  Keeps a request's `systems`, `flows` and `data_rows` to their own keys,
  all strings, trimmed, and refuses a system role that is not one of
  `roles/0` or a row without its main column (a system's `id`, a flow's
  `name`, a data row's `what`).
  """

  use Ash.Resource.Change

  @roles ~w(sends receives looked_up other)
  @keys %{
    systems: {~w(id role), "id"},
    flows: {~w(starts_when name does pipeline_id), "name"},
    data_rows: {~w(what from to sensitivity note), "what"}
  }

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
        rows =
          changeset
          |> Ash.Changeset.get_attribute(field)
          |> List.wrap()
          |> Enum.map(&row(&1, keys))
          |> Enum.reject(&(Map.get(&1, main, "") == ""))

        case Enum.find(rows, &(field == :systems and &1["role"] not in [nil | @roles])) do
          nil ->
            Ash.Changeset.force_change_attribute(changeset, field, rows)

          bad ->
            Ash.Changeset.add_error(changeset,
              field: :systems,
              message: "role %{role} is not one of sends, receives, looked_up, other",
              vars: [role: bad["role"]]
            )
        end
      else
        changeset
      end
    end)
  end

  defp row(row, keys) when is_map(row) do
    for key <- keys,
        value = row[key] || row[Map.fetch!(@atoms, key)],
        is_binary(value),
        value = String.trim(value),
        value != "",
        into: %{},
        do: {key, value}
  end

  defp row(_row, _keys), do: %{}
end
