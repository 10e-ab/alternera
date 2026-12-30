defmodule Alternera.Changes.TouchParent do
  @moduledoc """
  Counts a write of a part (a spec's scenario, a request's message, a
  pipeline's test) as a change of the record it belongs to, by setting that
  record's `changed_at`, which `Preparations.UpdatedSince` filters on. A
  removed part leaves no other trace of the change.

  `updated_at` is left alone: an editor open on the record sends it back
  (`expected_updated_at`), and somebody else's message must not refuse the
  save. Nothing else is written: no version, no broadcast, no `Ash` action.

  Options:

    * `parents`: the records to touch, `[{resource, key}]`, where `key` is
      the attribute of this record holding the id.
    * `via`: `{resource, key}` when this record's parts hang off another
      part: `parents` are then read from that row (a time entry's task holds
      the request).

  Only a record of the part's own tenant is touched.

  A row the database removes itself (an `on_delete`) runs no change, so it
  touches nothing.
  """

  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]

  alias Alternera.Repo

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      # Both: an update can move a part from one record to another.
      [changeset.data, record]
      |> Enum.flat_map(&targets(&1, opts[:via], opts[:parents]))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.each(&touch/1)

      {:ok, record}
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  # The row `via` names is gone already: nothing left to touch.
  defp targets(nil, _via, _parents), do: []

  defp targets(record, nil, parents) do
    for {resource, key} <- parents, id = id(record, key), do: {resource, id, record.tenant_id}
  end

  defp targets(record, {resource, key}, parents) do
    case id(record, key) do
      nil -> []
      id -> resource |> own_row(id, record.tenant_id) |> Repo.one() |> targets(nil, parents)
    end
  end

  defp id(record, key) do
    case record do
      %{^key => id} when is_binary(id) -> id
      _ -> nil
    end
  end

  # In the part's own tenant only, whatever id the part holds.
  defp touch({resource, id, tenant_id}) do
    Repo.update_all(own_row(resource, id, tenant_id), set: [changed_at: DateTime.utc_now()])
  end

  defp own_row(resource, id, tenant_id),
    do: from(row in resource, where: row.id == ^id and row.tenant_id == ^tenant_id)
end
