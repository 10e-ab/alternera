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
  `no_caller` ("true") says nothing is known to start the flow (an
  operation offered that no system calls yet): it is drawn and said with
  no start, whatever `from` holds.
  `comes_through` and `goes_through` are one system id each, a system in
  between on the way in (between the sender and Alternera) and on the way
  out (between Alternera and the receiver). None of them is checked
  against the request's systems: a system taken out of the request and
  put back finds its lines again, and the picture draws only the ones
  present (`Alternera.Intakes.FlowPath`).

  A flow's `pipeline_id` makes it built, so one that the change brings in
  must name a pipeline of the request's tenant; one the request held
  already stays, even if its pipeline is gone since.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  @roles ~w(sends receives sends_receives looked_up between other)
  @keys %{
    systems: {~w(id role), "id"},
    flows:
      {~w(starts_when name does pipeline_id from no_caller comes_through goes_through to), "name"},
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
            changeset
            |> Ash.Changeset.force_change_attribute(field, rows)
            |> check_pipelines(field, rows)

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

  # The pipelines new to the flows must be the tenant's.
  defp check_pipelines(changeset, :flows, rows) do
    held =
      for %{"pipeline_id" => id} <- List.wrap(changeset.data.flows), into: MapSet.new(), do: id

    new = for %{"pipeline_id" => id} <- rows, id not in held, uniq: true, do: id

    case tenant_pipelines(changeset, new) do
      {:ok, found} when length(found) == length(new) ->
        changeset

      {:ok, found} ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message: "pipeline %{ids} is not a pipeline of this tenant",
          vars: [ids: Enum.join(new -- found, ", ")]
        )

      :error ->
        Ash.Changeset.add_error(changeset,
          field: :flows,
          message: "the pipelines the flows name could not be read; try again"
        )
    end
  end

  defp check_pipelines(changeset, _field, _rows), do: changeset

  defp tenant_pipelines(_changeset, []), do: {:ok, []}

  defp tenant_pipelines(changeset, ids) do
    tenant = Ash.Changeset.get_attribute(changeset, :tenant_id) || changeset.tenant
    uuids = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    Alternera.Pipelines.Pipeline
    |> Ash.Query.filter(id in ^uuids)
    |> Ash.Query.select([:id])
    |> Ash.read(tenant: tenant, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        found = MapSet.new(pipelines, &to_string(&1.id))
        {:ok, Enum.filter(ids, &(&1 in found))}

      {:error, error} ->
        Logger.error("Reading the pipelines a request's flows name failed: #{inspect(error)}")
        :error
    end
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
