defmodule AlterneraProxy.Pipelines.Changes.ApplyRelease do
  @moduledoc """
  Pins a `PipelineRelease`'s selection and, with `activate?: true`, makes it
  what the proxy serves, in the row's transaction.

  A per-tenant advisory lock holds concurrent releases apart while the next
  number and the sets are read. What is pinned must read back after the
  pipeline's next save, so a pipeline older than its versions gets one here
  (`Revisions.pin/2`), and a revision that cannot be read refuses the release.
  The chosen pipelines' tests are frozen with them (`pinned_tests`), or on
  activation for a release made before that; a rollback keeps the ones of
  the release it goes back to. Their schedules are frozen the same way
  (`pinned_schedules`, `Schedules.Transfer`) and written once an activation
  commits: one the release creates arrives disabled, one that exists takes
  the release's settings and keeps whether it is on, and one the release
  does not hold is left alone. A schedule that cannot be written is logged
  and does not undo the activation.
  Activating, one `UPDATE` then moves every
  pipeline's `released_revision` to its entry in `items`, or to null for a
  pipeline the set does not hold, so it is all or nothing and neither takes a
  revision nor moves `updated_at`, which an open editor reads as someone
  else's save.

  The caches are cleared after the commit
  (`ClearCacheAfterChange.announce/1`): cleared inside the transaction, a
  concurrent request would fill them from the rows before it.
  """

  use Ash.Resource.Change

  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.Changes.ClearCacheAfterChange
  alias AlterneraProxy.Pipelines.Hooks
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Pipelines.Schedules.Transfer
  alias AlterneraProxy.Pipelines.SchemaRegistry
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SystemActor
  alias Ecto.Adapters.SQL

  @impl true
  def change(%{action_type: :create} = changeset, opts, context) do
    activate? = Keyword.fetch!(opts, :activate?)

    changeset
    |> put_actor(if(activate?, do: :released_by_id, else: :created_by_id), context.actor)
    |> Ash.Changeset.before_action(&prepare(&1, activate?))
    |> activates(activate?)
  end

  def change(changeset, _opts, context) do
    changeset
    |> put_actor(:released_by_id, context.actor)
    |> Ash.Changeset.before_action(&prepare_activation/1)
    |> activates(true)
  end

  defp activates(changeset, false), do: changeset

  defp activates(changeset, true) do
    changeset
    |> Ash.Changeset.after_action(&move_pointers/2)
    |> Ash.Changeset.after_transaction(fn
      _changeset, {:ok, release} = result ->
        ClearCacheAfterChange.announce(release.tenant_id)
        write_schedules(release)
        result

      _changeset, {:error, _error} = result ->
        result
    end)
  end

  # A system actor (an import applied by a job) releases as nobody.
  defp put_actor(changeset, attribute, %User{id: id}),
    do: Ash.Changeset.force_change_attribute(changeset, attribute, id)

  defp put_actor(changeset, _attribute, _actor), do: changeset

  defp prepare(changeset, activate?) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    with :ok <- lock(tenant_id),
         {:ok, number} <- next_number(tenant_id),
         {:ok, set} <- chosen_set(changeset, tenant_id),
         :ok <- Revisions.pin(tenant_id, set),
         {:ok, tests} <- pinned_tests(changeset, set, tenant_id),
         {:ok, schedules} <- pinned_schedules(changeset, set, tenant_id),
         {:ok, schemas} <- pinned_schemas(changeset, tenant_id),
         {:ok, definitions} <- pinned_definitions(changeset, tenant_id) do
      changeset
      |> Ash.Changeset.force_change_attribute(:number, number)
      |> Ash.Changeset.force_change_attribute(:pinned_schemas, schemas)
      |> Ash.Changeset.force_change_attribute(:pinned_definitions, definitions)
      |> Ash.Changeset.force_change_attribute(:selection, set)
      |> Ash.Changeset.force_change_attribute(:pinned_tests, tests)
      |> Ash.Changeset.force_change_attribute(:pinned_schedules, schedules)
      |> put_activated(activate?, set)
    else
      {:error, error} -> refuse(changeset, tenant_id, error)
    end
  end

  # The row is read again under the lock: two people pressing Activate read
  # it ready before either wrote.
  defp prepare_activation(changeset) do
    %{id: id, tenant_id: tenant_id, selection: selection, pinned_tests: tests} = changeset.data

    with :ok <- lock(tenant_id),
         :ok <- still_ready(id),
         {:ok, items} <- over_live(selection, tenant_id),
         :ok <- Revisions.pin(tenant_id, items),
         {:ok, tests} <- tests_on_activation(tests, selection, tenant_id) do
      changeset
      |> put_activated(true, items)
      |> Ash.Changeset.force_change_attribute(:pinned_tests, tests)
      |> Ash.Changeset.force_change_attribute(
        :pinned_schedules,
        changeset.data.pinned_schedules || frozen_schedules(selection, tenant_id)
      )
    else
      {:error, error} -> refuse(changeset, tenant_id, error)
    end
  end

  # Every schema at its revision now, or a rollback's release's, so going
  # back brings back the bodies it was made with (`SchemaRegistry`).
  defp pinned_schemas(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> SchemaRegistry.current_revisions(tenant_id)
      release_id -> earlier_schemas(release_id, tenant_id)
    end
  end

  # Every API definition at its revision now, or a rollback's release's.
  defp pinned_definitions(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> ApiDefinitions.current_revisions(tenant_id)
      release_id -> earlier_definitions(release_id, tenant_id)
    end
  end

  defp earlier_definitions(release_id, tenant_id) do
    case SQL.query(
           Repo,
           "SELECT pinned_definitions FROM pipeline_releases WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[pins]]}} -> {:ok, pins}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp earlier_schemas(release_id, tenant_id) do
    case SQL.query(
           Repo,
           "SELECT pinned_schemas FROM pipeline_releases WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[pins]]}} -> {:ok, pins}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp tests_on_activation(nil, selection, tenant_id),
    do: Hooks.freeze_pipeline_tests(Map.keys(selection), tenant_id)

  defp tests_on_activation(tests, _selection, _tenant_id), do: {:ok, tests}

  defp pinned_tests(changeset, set, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> Hooks.freeze_pipeline_tests(Map.keys(set), tenant_id)
      release_id -> earlier_tests(release_id)
    end
  end

  defp pinned_schedules(changeset, set, tenant_id) do
    case {Ash.Changeset.get_argument(changeset, :schedules),
          Ash.Changeset.get_argument(changeset, :from_release_id)} do
      {%{} = given, _release_id} -> {:ok, given}
      {nil, nil} -> {:ok, frozen_schedules(set, tenant_id)}
      {nil, release_id} -> earlier_schedules(release_id)
    end
  end

  defp frozen_schedules(set, tenant_id), do: Transfer.documents(Map.keys(set), tenant_id)

  # A release made before schedules were frozen holds none: going back to
  # it leaves the schedules alone.
  defp earlier_schedules(release_id) do
    case SQL.query(Repo, "SELECT pinned_schedules FROM pipeline_releases WHERE id = $1", [
           Ecto.UUID.dump!(release_id)
         ]) do
      {:ok, %{rows: [[schedules]]}} -> {:ok, schedules || %{}}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  # After the commit, so a schedule's own save (and its announcement to the
  # runners) sees the pipelines the release put live. A pipeline the
  # release holds that was deleted since has no schedules to write.
  defp write_schedules(%{pinned_schedules: %{} = pinned, tenant_id: tenant_id, items: items})
       when map_size(pinned) > 0 do
    live = items || %{}

    for {pipeline_id, [_ | _] = docs} <- pinned, Map.has_key?(live, pipeline_id) do
      Transfer.write(pipeline_id, docs, tenant_id, SystemActor.new())
    end

    :ok
  end

  defp write_schedules(_release), do: :ok

  defp earlier_tests(release_id) do
    case SQL.query(Repo, "SELECT pinned_tests FROM pipeline_releases WHERE id = $1", [
           Ecto.UUID.dump!(release_id)
         ]) do
      {:ok, %{rows: [[tests]]}} -> {:ok, tests}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  defp put_activated(changeset, false, _items), do: changeset

  defp put_activated(changeset, true, items) do
    changeset
    |> Ash.Changeset.force_change_attribute(:items, items)
    |> Ash.Changeset.force_change_attribute(:activated_at, DateTime.utc_now())
  end

  defp refuse(changeset, tenant_id, error) do
    Logger.error("Failed to prepare a release of tenant #{tenant_id}: #{inspect(error)}")
    Ash.Changeset.add_error(changeset, message: "could not prepare the release")
  end

  @doc """
  Takes the tenant's release lock until the transaction ends. A release being
  made, activated or discarded holds it.
  """
  @spec lock(String.t()) :: :ok | {:error, term()}
  def lock(tenant_id) do
    with {:ok, _locked} <-
           SQL.query(Repo, "SELECT pg_advisory_xact_lock(hashtext($1))", [
             "pipeline_release:#{tenant_id}"
           ]) do
      :ok
    end
  end

  @doc "Whether release `id` is still ready, read from the row: run it under `lock/1`."
  @spec still_ready(String.t()) :: :ok | {:error, term()}
  def still_ready(id) do
    case SQL.query(Repo, "SELECT activated_at FROM pipeline_releases WHERE id = $1", [
           Ecto.UUID.dump!(id)
         ]) do
      {:ok, %{rows: [[nil]]}} -> :ok
      {:ok, _rows} -> {:error, :release_not_ready}
      {:error, error} -> {:error, error}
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

  defp chosen_set(changeset, tenant_id) do
    case {Ash.Changeset.get_argument(changeset, :revisions),
          Ash.Changeset.get_argument(changeset, :from_release_id)} do
      {%{} = revisions, _release_id} -> {:ok, revisions}
      {nil, nil} -> current_revisions(changeset, tenant_id)
      {nil, release_id} -> earlier_items(release_id, tenant_id)
    end
  end

  # The chosen pipelines at their current revision, or every pipeline.
  defp current_revisions(changeset, tenant_id) do
    chosen = Ash.Changeset.get_argument(changeset, :pipeline_ids)

    with {:ok, rows} <- pipeline_rows(tenant_id) do
      {:ok,
       for [id, revision, _released] <- rows, is_nil(chosen) or id in chosen, into: %{} do
         {id, revision}
       end}
    end
  end

  # What is live, with the selection over it. A pipeline deleted since it
  # was selected has no row to release.
  defp over_live(selection, tenant_id) do
    with {:ok, rows} <- pipeline_rows(tenant_id) do
      {:ok,
       Enum.reduce(rows, %{}, fn [id, _revision, released], acc ->
         case Map.get(selection, id, released) do
           nil -> acc
           revision -> Map.put(acc, id, revision)
         end
       end)}
    end
  end

  defp pipeline_rows(tenant_id) do
    with {:ok, %{rows: rows}} <-
           SQL.query(
             Repo,
             "SELECT id::text, revision, released_revision FROM pipelines WHERE tenant_id = $1",
             [Ecto.UUID.dump!(tenant_id)]
           ) do
      {:ok, rows}
    end
  end

  defp earlier_items(release_id, tenant_id) do
    case SQL.query(
           Repo,
           "SELECT items FROM pipeline_releases WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[%{} = items]]}} -> {:ok, items}
      {:ok, %{rows: [[nil]]}} -> {:error, :release_never_active}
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
