defmodule AlterneraProxy.Pipelines.SchemaRegistry.LockedSave do
  @moduledoc """
  The update of a stored `Schema` under a row lock: in a `before_action`
  (inside the update's transaction) the row is read again `FOR UPDATE`, and

  * when the caller names the `updated_at` it read (`expected_updated_at`,
    the editors pass the one they opened) and the row has moved since, the
    save is refused, so an editor opened before someone else's save never
    writes over it;
  * when the body changes, `revision` is the locked row's plus one, not the
    one the caller read: two saves from the same read would otherwise both
    take the same next revision, and a release that pinned it would read
    whichever body was written last (`SchemaRegistry.revision_body/3`).

  A concurrent save blocks on the lock until the first commits. A failed
  read is logged and fails the update; a row gone since it was read is left
  to the update to fail on.
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Ash.Error.Changes.InvalidArgument

  @impl true
  def change(changeset, _opts, _context), do: Ash.Changeset.before_action(changeset, &locked/1)

  defp locked(changeset) do
    case locked_row(changeset) do
      {:ok, nil} ->
        changeset

      {:ok, row} ->
        if stale?(changeset, row),
          do: {:error, stale_error(changeset)},
          else: bump(changeset, row.revision)

      {:error, error} ->
        Logger.error(
          "Failed to lock schema #{changeset.data.name} (#{changeset.data.id}) for its save: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp locked_row(changeset) do
    id = changeset.data.id

    changeset.resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :revision, :updated_at])
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(authorize?: false, tenant: changeset.tenant || changeset.data.tenant_id)
  end

  defp stale?(changeset, row) do
    case Ash.Changeset.get_argument(changeset, :expected_updated_at) do
      %DateTime{} = expected -> DateTime.compare(expected, row.updated_at) != :eq
      _none -> false
    end
  end

  defp stale_error(changeset) do
    name = changeset.data.name

    Logger.warning(
      "Schema #{name} (#{changeset.data.id}) not saved: it was saved elsewhere since"
    )

    InvalidArgument.exception(
      field: :expected_updated_at,
      message:
        "#{name} was saved elsewhere since it was opened here. Load the saved schema " <>
          "(Discard, or open it again) and make the change again"
    )
  end

  defp bump(changeset, revision) do
    if Ash.Changeset.changing_attribute?(changeset, :body),
      do: Ash.Changeset.force_change_attribute(changeset, :revision, revision + 1),
      else: changeset
  end
end
