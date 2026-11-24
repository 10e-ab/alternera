defmodule AlterneraProxy.Pipelines.Changes.EditSelection do
  @moduledoc """
  Changes what a ready `PipelineRelease` holds: the pipelines in `add` at
  their current revision (one already held moves to it), those in
  `revisions` at exactly the revision given, those in `remove` taken out. An activated release is the log and is refused, as is a
  release left holding nothing (discard it instead).

  Under the release lock (`ApplyRelease.lock/1`) the row is read again, so
  an Activate that committed after the caller read it is not edited. What
  is added is pinned (`Revisions.pin/2`) as `ApplyRelease` pins a new
  release, and its tests frozen into `pinned_tests` beside the others; a
  release made before tests were frozen keeps nil, frozen on activation.
  Its triggers go into `pinned_triggers` the same way.

  The API versions the release recorded (`api_versions`) stay as they
  are; a definition it recorded none of takes its Active version now, so
  a pipeline added that names an API made active since can join. A
  pipeline added that names an API with no version among them is refused,
  as a new release refuses it (`ApiDefinitions.DraftLinks`).
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions.ApiVersions
  alias AlterneraProxy.Pipelines.ApiDefinitions.DraftLinks
  alias AlterneraProxy.Pipelines.Changes.ApplyRelease
  alias AlterneraProxy.Pipelines.Hooks
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Pipelines.Triggers.Transfer
  alias AlterneraProxy.Repo
  alias Ecto.Adapters.SQL

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &edit/1)
  end

  defp edit(changeset) do
    %{id: id, tenant_id: tenant_id} = changeset.data
    add = Enum.map(Ash.Changeset.get_argument(changeset, :add) || [], &to_string/1)
    remove = Enum.map(Ash.Changeset.get_argument(changeset, :remove) || [], &to_string/1)
    exact = exact(Ash.Changeset.get_argument(changeset, :revisions) || %{})

    with :ok <- ApplyRelease.lock(tenant_id),
         {:ok, selection, tests, recorded} <- read_ready(id),
         {:ok, versions} <- with_active(recorded, tenant_id),
         {:ok, current} <- current_revisions(tenant_id, add ++ Map.keys(exact)),
         added = Map.merge(Map.take(current, add), exact),
         selection = selection |> Map.drop(remove) |> Map.merge(added),
         :ok <- not_empty(selection),
         :ok <- Revisions.pin(tenant_id, added),
         :ok <- DraftLinks.check(tenant_id, added, versions),
         {:ok, tests} <- tests(tests, Map.keys(added), remove, tenant_id) do
      changeset
      |> Ash.Changeset.force_change_attribute(:selection, selection)
      |> Ash.Changeset.force_change_attribute(:pinned_tests, tests)
      |> Ash.Changeset.force_change_attribute(:api_versions, versions)
      |> Ash.Changeset.force_change_attribute(
        :pinned_triggers,
        triggers(changeset.data.pinned_triggers, Map.keys(added), remove, tenant_id)
      )
    else
      {:error, error} ->
        Logger.warning("Refused to change what release #{id} holds: #{inspect(error)}")
        Ash.Changeset.add_error(changeset, message: message(error))
    end
  end

  defp read_ready(id) do
    case SQL.query(
           Repo,
           "SELECT selection, pinned_tests, api_versions, activated_at FROM pipeline_releases " <>
             "WHERE id = $1",
           [Ecto.UUID.dump!(id)]
         ) do
      {:ok, %{rows: [[selection, tests, versions, nil]]}} ->
        {:ok, selection || %{}, tests, versions || %{}}

      {:ok, %{rows: [_activated]}} ->
        {:error, :release_not_ready}

      {:ok, %{rows: []}} ->
        {:error, :release_not_found}

      {:error, error} ->
        {:error, error}
    end
  end

  # The recorded versions, with the Active version of each definition they
  # hold none of.
  defp with_active(recorded, tenant_id) do
    case ApiVersions.active(tenant_id) do
      {:ok, active} -> {:ok, Map.merge(active, recorded)}
      :error -> {:error, :api_versions_unread}
    end
  end

  # Pipeline id => a positive revision; anything else is left out (logged).
  defp exact(revisions) do
    for {id, revision} <- revisions, reduce: %{} do
      acc ->
        case {Ecto.UUID.cast(to_string(id)), revision} do
          {{:ok, id}, revision} when is_integer(revision) and revision > 0 ->
            Map.put(acc, id, revision)

          _invalid ->
            Logger.warning("Ignoring revision #{inspect(revision)} of #{inspect(id)}")
            acc
        end
    end
  end

  defp current_revisions(_tenant_id, []), do: {:ok, %{}}

  defp current_revisions(tenant_id, ids) do
    ids = Enum.uniq(ids)

    case SQL.query(
           Repo,
           "SELECT id::text, revision FROM pipelines WHERE tenant_id = $1 AND id::text = ANY($2)",
           [Ecto.UUID.dump!(tenant_id), ids]
         ) do
      {:ok, %{rows: rows}} when length(rows) == length(ids) ->
        {:ok, Map.new(rows, fn [id, revision] -> {id, revision} end)}

      {:ok, %{rows: rows}} ->
        found = Enum.map(rows, &hd/1)
        {:error, {:pipelines_not_found, ids -- found}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp not_empty(selection) when map_size(selection) == 0, do: {:error, :empty_release}
  defp not_empty(_selection), do: :ok

  defp tests(nil, _added, _remove, _tenant_id), do: {:ok, nil}

  defp tests(tests, added, remove, tenant_id) do
    with {:ok, frozen} <- freeze(added, tenant_id) do
      {:ok, tests |> Map.drop(remove ++ added) |> Map.merge(frozen)}
    end
  end

  # A pipeline added or taken out takes its triggers with it; one held
  # already keeps the ones frozen with it.
  defp triggers(nil, _added, _remove, _tenant_id), do: nil

  defp triggers(pinned, added, remove, tenant_id) do
    pinned |> Map.drop(remove ++ added) |> Map.merge(Transfer.documents(added, tenant_id))
  end

  defp freeze([], _tenant_id), do: {:ok, %{}}
  defp freeze(ids, tenant_id), do: Hooks.freeze_pipeline_tests(ids, tenant_id)

  defp message({:draft_links, messages}), do: DraftLinks.message(messages)
  defp message(:release_not_ready), do: "an activated release cannot be changed"
  defp message(:empty_release), do: "a release must hold a pipeline: discard it instead"
  defp message(_error), do: "could not change the release"
end
