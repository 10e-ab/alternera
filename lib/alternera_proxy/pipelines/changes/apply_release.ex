defmodule AlterneraProxy.Pipelines.Changes.ApplyRelease do
  @moduledoc """
  Makes a `PipelineRelease` row what the proxy serves, in the row's
  transaction.

  A per-tenant advisory lock holds concurrent releases apart while the next
  number and the set are read. One `UPDATE` then moves every pipeline's
  `released_revision` to its entry in `items`, or to null for a pipeline the
  set does not hold, so a release is all or nothing and neither takes a
  revision nor moves `updated_at`, which an open editor reads as someone
  else's save.

  The caches are cleared after the commit
  (`ClearCacheAfterChange.announce/1`): cleared inside the transaction, a
  concurrent request would fill them from the rows before it.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Pipelines.Changes.ClearCacheAfterChange
  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> put_released_by(context.actor)
    |> Ash.Changeset.before_action(&prepare/1)
    |> Ash.Changeset.after_action(&move_pointers/2)
    |> Ash.Changeset.after_transaction(fn
      _changeset, {:ok, release} = result ->
        ClearCacheAfterChange.announce(release.tenant_id)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  # A system actor (an import applied by a job) releases as nobody.
  defp put_released_by(changeset, %User{id: id}),
    do: Ash.Changeset.force_change_attribute(changeset, :released_by_id, id)

  defp put_released_by(changeset, _actor), do: changeset

  defp prepare(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    with {:ok, _locked} <-
           SQL.query(Repo, "SELECT pg_advisory_xact_lock(hashtext($1))", [
             "pipeline_release:#{tenant_id}"
           ]),
         {:ok, number} <- next_number(tenant_id),
         {:ok, items} <- items(changeset, tenant_id) do
      changeset
      |> Ash.Changeset.force_change_attribute(:number, number)
      |> Ash.Changeset.force_change_attribute(:items, items)
    else
      {:error, error} ->
        Logger.error("Failed to prepare a release of tenant #{tenant_id}: #{inspect(error)}")
        Ash.Changeset.add_error(changeset, message: "could not prepare the release")
    end
  end

  defp next_number(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT coalesce(max(number), 0) + 1 FROM pipeline_releases WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[number]]}} -> {:ok, number}
      {:error, error} -> {:error, error}
    end
  end

  defp items(changeset, tenant_id) do
    case {Ash.Changeset.get_argument(changeset, :revisions),
          Ash.Changeset.get_argument(changeset, :from_release_id)} do
      {%{} = revisions, _release_id} -> {:ok, revisions}
      {nil, nil} -> merged_items(changeset, tenant_id)
      {nil, release_id} -> earlier_items(release_id, tenant_id)
    end
  end

  # What is released now, with the chosen pipelines at their current revision.
  defp merged_items(changeset, tenant_id) do
    chosen = Ash.Changeset.get_argument(changeset, :pipeline_ids)

    with {:ok, %{rows: rows}} <-
           SQL.query(
             Repo,
             "SELECT id::text, revision, released_revision FROM pipelines WHERE tenant_id = $1",
             [Ecto.UUID.dump!(tenant_id)]
           ) do
      {:ok,
       Enum.reduce(rows, %{}, fn [id, revision, released], acc ->
         cond do
           is_nil(chosen) or id in chosen -> Map.put(acc, id, revision)
           is_integer(released) -> Map.put(acc, id, released)
           true -> acc
         end
       end)}
    end
  end

  defp earlier_items(release_id, tenant_id) do
    case SQL.query(
           Repo,
           "SELECT items FROM pipeline_releases WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[items]]}} -> {:ok, items}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp move_pointers(_changeset, release) do
    case SQL.query(
           Repo,
           """
           UPDATE pipelines
           SET released_revision = ($2::jsonb ->> id::text)::bigint
           WHERE tenant_id = $1
           """,
           [Ecto.UUID.dump!(release.tenant_id), release.items]
         ) do
      {:ok, _result} ->
        {:ok, release}

      {:error, error} ->
        Logger.error(
          "Failed to apply release #{release.number} of tenant #{release.tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end
end
