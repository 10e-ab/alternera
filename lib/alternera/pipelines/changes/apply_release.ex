defmodule Alternera.Pipelines.Changes.ApplyRelease do
  @moduledoc """
  Pins a `PipelineRelease`'s selection and, with `activate?: true`, makes it
  what the proxy serves, in the row's transaction.

  A per-tenant advisory lock holds concurrent releases apart while the next
  number and the sets are read. What is pinned must read back after the
  pipeline's next save, so a pipeline older than its versions gets one here
  (`Revisions.pin/2`), and a revision that cannot be read refuses the release.
  The chosen pipelines' tests are frozen with them (`pinned_tests`), or on
  activation for a release made before that; a rollback keeps the ones of
  the release it goes back to. Their triggers are frozen the same way
  (`pinned_triggers`, `Triggers.Transfer`) and written once an activation
  commits: one the release creates arrives disabled, one that exists takes
  the release's settings and keeps whether it is on, and one the release
  does not hold is left alone. A trigger that cannot be written is logged
  and does not undo the activation.
  Activating, one `UPDATE` then moves every
  pipeline's `released_revision` to its entry in `items`, or to null for a
  pipeline the set does not hold, so it is all or nothing and neither takes a
  revision nor moves `updated_at`, which an open editor reads as someone
  else's save.

  A release records the Active version of every API definition that has
  one (`api_versions`, `ApiDefinitions.ApiVersions`; a rollback's those of
  the release it goes back to, an imported release's those its file
  recorded, the `:api_versions` argument), which live traffic reads while it is
  active; an activation keeps what was recorded when the release was
  made, so an API version made active meanwhile waits for the next
  release (a ready release that recorded none, made before releases
  recorded them, takes the Active versions on activation). It uses released API versions only: a pipeline it holds whose
  step reads a draft, or names an API with no recorded version, refuses
  it and its activation (`ApiDefinitions.DraftLinks`), a rollback and
  turning release control on aside. It also pins every API definition and
  registry schema at its stored revision, and records when it was made
  (`api_releases_as_of`, a rollback's the release's it goes back to; a
  ready release's is moved to when it is activated): a step with a
  version range of its own picks among the API definition releases made
  by then while it is active (`ApiDefinitions.Versions.cutoff/2`). A ready release gets the next minor
  version unless one is given (`Pipelines.Semver`).

  The caches are cleared after the commit
  (`ClearCacheAfterChange.announce/1`): cleared inside the transaction, a
  concurrent request would fill them from the rows before it.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Accounts.User
  alias Alternera.Pipelines.ApiDefinitions
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.DraftLinks
  alias Alternera.Pipelines.ApiExamples
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.GoesLive
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.SchemaRegistry
  alias Alternera.Pipelines.Semver
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ash.Error.Changes.InvalidChanges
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
    |> Ash.Changeset.after_action(&settle(&1, &2, context.actor))
  end

  defp activates(changeset, false), do: changeset

  defp activates(changeset, true) do
    changeset
    |> Ash.Changeset.after_action(&move_pointers/2)
    |> Ash.Changeset.after_transaction(fn
      _changeset, {:ok, release} = result ->
        ClearCacheAfterChange.announce(release.tenant_id)
        write_triggers(release)
        GoesLive.committed(release.tenant_id)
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
         {:ok, api_versions} <- api_versions(changeset, tenant_id),
         :ok <- no_draft_links(changeset, tenant_id, set, api_versions, activate?),
         {:ok, version} <- version(changeset, tenant_id, activate?),
         {:ok, as_of} <- api_releases_as_of(changeset, tenant_id),
         {:ok, tests} <- pinned_tests(changeset, set, tenant_id),
         {:ok, triggers} <- pinned_triggers(changeset, set, tenant_id),
         {:ok, schemas} <- pinned_schemas(changeset, tenant_id),
         {:ok, examples} <- pinned_examples(changeset, tenant_id),
         {:ok, definitions} <- pinned_definitions(changeset, tenant_id) do
      changeset
      |> Ash.Changeset.force_change_attribute(:number, number)
      |> Ash.Changeset.force_change_attribute(:version, version)
      |> Ash.Changeset.force_change_attribute(:api_releases_as_of, as_of)
      |> Ash.Changeset.force_change_attribute(:pinned_schemas, schemas)
      |> Ash.Changeset.force_change_attribute(:pinned_examples, examples)
      |> Ash.Changeset.force_change_attribute(:pinned_definitions, definitions)
      |> Ash.Changeset.force_change_attribute(:api_versions, api_versions)
      |> Ash.Changeset.force_change_attribute(:selection, set)
      |> Ash.Changeset.force_change_attribute(:pinned_tests, tests)
      |> Ash.Changeset.force_change_attribute(:pinned_triggers, triggers)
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
         {:ok, recorded} <- recorded_versions(changeset.data),
         # Its pipelines are read again at their revisions against the
         # versions it recorded: an imported release was never checked.
         :ok <- DraftLinks.check(tenant_id, selection, recorded),
         {:ok, before} <- over_live(%{}, tenant_id),
         {:ok, items} <- over_live(selection, tenant_id),
         :ok <- Revisions.pin(tenant_id, items),
         {:ok, tests} <- tests_on_activation(tests, selection, tenant_id) do
      changeset
      |> put_activated(true, items)
      |> Ash.Changeset.put_context(:served_before, before)
      # Live traffic reads the definition releases there are when it goes
      # live, not when it was prepared: a pipeline added since may name one
      # made after (`ApiDefinitions.Versions.cutoff/2`).
      |> Ash.Changeset.force_change_attribute(:api_releases_as_of, DateTime.utc_now())
      |> Ash.Changeset.force_change_attribute(:pinned_tests, tests)
      |> Ash.Changeset.force_change_attribute(:api_versions, recorded)
      |> Ash.Changeset.force_change_attribute(
        :pinned_triggers,
        changeset.data.pinned_triggers || frozen_triggers(selection, tenant_id)
      )
    else
      {:error, error} -> refuse(changeset, tenant_id, error)
    end
  end

  # The versions a ready release recorded; one made before releases
  # recorded them takes the Active versions now, as a release made now
  # would, and records them on activation.
  defp recorded_versions(%{api_versions: %{} = recorded}), do: {:ok, recorded}

  defp recorded_versions(%{tenant_id: tenant_id}) do
    case ApiVersions.active(tenant_id) do
      {:ok, versions} -> {:ok, versions}
      :error -> {:error, :api_versions_unread}
    end
  end

  # A rollback goes back to a set a release made before, and turning
  # release control on releases what is served: neither is checked
  # (`ApiDefinitions.ApiVersions` says what such a release's definitions
  # without a recorded version read).
  # Otherwise the set must use released API versions
  # (`ApiDefinitions.DraftLinks`).
  defp no_draft_links(changeset, tenant_id, set, api_versions, activate?) do
    # `:release`, the only create that activates, is used for those two.
    if activate? or Ash.Changeset.get_argument(changeset, :from_release_id) != nil,
      do: :ok,
      else: DraftLinks.check(tenant_id, set, api_versions)
  end

  # The Active version of every API definition now, a rollback's
  # release's, or the ones given (`:api_versions`, an imported release's,
  # as its file recorded them) (`ApiDefinitions.ApiVersions`).
  defp api_versions(changeset, tenant_id) do
    given = Ash.Changeset.get_argument(changeset, :api_versions)

    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil when is_map(given) ->
        {:ok, given}

      nil ->
        case ApiVersions.active(tenant_id) do
          {:ok, versions} -> {:ok, versions}
          :error -> {:error, :api_versions_unread}
        end

      release_id ->
        with {:ok, versions} <- earlier_pins(release_id, tenant_id, "api_versions") do
          {:ok, versions || %{}}
        end
    end
  end

  # The version given, or for a ready release without one the next minor
  # (`Semver.next/2`). A release made live at once (release control turned
  # on, a rollback) has none unless given. An import's version that is taken
  # here gives way to the next one; anyone else's is refused.
  defp version(changeset, tenant_id, activate?) do
    given = Ash.Changeset.get_attribute(changeset, :version)
    imported? = Ash.Changeset.get_attribute(changeset, :imported_from) != nil

    with {:ok, taken} <- versions(tenant_id) do
      cond do
        is_nil(given) and activate? -> {:ok, nil}
        is_nil(given) -> {:ok, Semver.next(taken, :minor)}
        given not in taken -> {:ok, given}
        imported? -> {:ok, Semver.next(taken, :minor)}
        true -> {:error, {:version_taken, given}}
      end
    end
  end

  defp versions(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT version FROM pipeline_releases WHERE tenant_id = $1 AND version IS NOT NULL",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, fn [version] -> version end)}
      {:error, error} -> {:error, error}
    end
  end

  # The newest API definition release live traffic may read while this
  # release is active (`ApiDefinitions.Versions.cutoff/2`): now, or a
  # rollback's release's, so going back reads what it read.
  defp api_releases_as_of(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> {:ok, DateTime.utc_now()}
      release_id -> earlier_as_of(release_id, tenant_id)
    end
  end

  defp earlier_as_of(release_id, tenant_id) do
    case SQL.query(
           Repo,
           "SELECT coalesce(api_releases_as_of, inserted_at) FROM pipeline_releases " <>
             "WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[%DateTime{} = at]]}} -> {:ok, at}
      {:ok, %{rows: [[%NaiveDateTime{} = at]]}} -> {:ok, DateTime.from_naive!(at, "Etc/UTC")}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  # Every schema at its revision now, or a rollback's release's, so going
  # back brings back the bodies it was made with (`SchemaRegistry`).
  defp pinned_schemas(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> SchemaRegistry.current_revisions(tenant_id)
      release_id -> earlier_pins(release_id, tenant_id, "pinned_schemas")
    end
  end

  # Every API example at its revision and position now
  # (`ApiExamples.pin/0`), or a rollback's release's as it pinned them: what
  # a Serve API step publishes with the definition (`ApiExamples`).
  defp pinned_examples(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> ApiExamples.current_pins(tenant_id)
      release_id -> earlier_pins(release_id, tenant_id, "pinned_examples")
    end
  end

  # The pins of the release rolled back to: its `column`
  # (`pinned_schemas`, `pinned_definitions`, `pinned_examples`).
  defp earlier_pins(release_id, tenant_id, column) do
    case SQL.query(
           Repo,
           "SELECT #{column} FROM pipeline_releases WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(release_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [[pins]]}} ->
        {:ok, pins}

      {:ok, %{rows: []}} ->
        Logger.warning(
          "Release #{release_id} to roll back to is not one of tenant #{tenant_id}'s"
        )

        {:error, :release_not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read #{column} of release #{release_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  # Every API definition at its revision now, or a rollback's release's.
  defp pinned_definitions(changeset, tenant_id) do
    case Ash.Changeset.get_argument(changeset, :from_release_id) do
      nil -> ApiDefinitions.current_revisions(tenant_id)
      release_id -> earlier_pins(release_id, tenant_id, "pinned_definitions")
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

  defp pinned_triggers(changeset, set, tenant_id) do
    case {Ash.Changeset.get_argument(changeset, :triggers),
          Ash.Changeset.get_argument(changeset, :from_release_id)} do
      {%{} = given, _release_id} -> {:ok, given}
      {nil, nil} -> {:ok, frozen_triggers(set, tenant_id)}
      {nil, release_id} -> earlier_triggers(release_id)
    end
  end

  defp frozen_triggers(set, tenant_id), do: Transfer.documents(Map.keys(set), tenant_id)

  # A release made before triggers were frozen holds none: going back to
  # it leaves the triggers alone.
  defp earlier_triggers(release_id) do
    case SQL.query(Repo, "SELECT pinned_triggers FROM pipeline_releases WHERE id = $1", [
           Ecto.UUID.dump!(release_id)
         ]) do
      {:ok, %{rows: [[triggers]]}} -> {:ok, triggers || %{}}
      {:ok, %{rows: []}} -> {:error, :release_not_found}
      {:error, error} -> {:error, error}
    end
  end

  # After the commit, so a trigger's own save (and its announcement to the
  # runners) sees the pipelines the release put live. A pipeline the
  # release holds that was deleted since has no triggers to write.
  defp write_triggers(%{pinned_triggers: %{} = pinned, tenant_id: tenant_id, items: items})
       when map_size(pinned) > 0 do
    live = items || %{}

    for {pipeline_id, [_ | _] = docs} <- pinned, Map.has_key?(live, pipeline_id) do
      Transfer.write(pipeline_id, docs, tenant_id, SystemActor.new())
    end

    :ok
  end

  defp write_triggers(_release), do: :ok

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

  defp refuse(changeset, tenant_id, {:draft_links, messages}) do
    Logger.warning(
      "Refused a release of tenant #{tenant_id} with draft links: #{inspect(messages)}"
    )

    Ash.Changeset.add_error(changeset, message: DraftLinks.message(messages))
  end

  defp refuse(changeset, tenant_id, :api_versions_unread) do
    Logger.error("Refused a release of tenant #{tenant_id}: its API versions could not be read")
    Ash.Changeset.add_error(changeset, message: "the API versions could not be read; try again")
  end

  defp refuse(changeset, tenant_id, {:version_taken, version}) do
    Logger.warning("Refused a release of tenant #{tenant_id}: version #{version} is taken")

    Ash.Changeset.add_error(changeset,
      field: :version,
      message: "version #{version} is released already"
    )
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

  # What goes live with the release's pipelines, once they are served. Not
  # for a rollback, which is a create.
  defp settle(changeset, release, actor) do
    made_live = %{
      environment_id: nil,
      selection: release.selection || %{},
      before: changeset.context.served_before
    }

    case GoesLive.settle(release.tenant_id, made_live, actor) do
      :ok ->
        {:ok, release}

      {:error, {:goes_live, text}} ->
        Logger.warning("Release #{release.id} not activated: #{text}")
        {:error, InvalidChanges.exception(fields: [:id], message: text)}

      {:error, error} ->
        Logger.error(
          "What goes live with release #{release.id} was not written: #{inspect(error)}"
        )

        {:error, error}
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
