defmodule Alternera.Pipelines.Releases do
  @moduledoc """
  Which saved state of a tenant's pipelines a request gets, and the releases
  that decide it: made ready (`create/3`), then activated (`activate/3`) or
  exported.

  With the tenant's `release_control` off a save goes live at once, as it
  always did. With it on, the stored row is the *candidate* and everyone
  gets the revision `released_revision` names, read back from its version
  (`Revisions`). A pipeline never released is out of the live list; a
  disabled row is out of it whatever was released, so the off switch does
  not wait for a release. A pipeline a migration holds (`MigrationUnit`) is
  out of it too. `live_pipelines/1` is what the engine's list and a
  compile are built from.

  A request in a named environment gets what that environment serves
  instead (`Pipelines.EnvironmentReleases`): what is saved, or the releases
  made live in it. Trying a release before it goes live here is making it
  live in such an environment first.
  """

  require Ash.Query
  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Pipelines.ActivationGuards
  alias Alternera.Pipelines.CallTargets
  alias Alternera.Pipelines.ChangeRevert
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.CompilationSupervisor
  alias Alternera.Pipelines.CompiledModule
  alias Alternera.Pipelines.GoesLive
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.OverLimitNotices
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.Storage
  alias Alternera.Pipelines.Triggers.Transfer
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Ash.Error.Changes.InvalidArgument

  @doc "A release as a person reads it."
  @spec label(PipelineRelease.t()) :: String.t()
  def label(%{version: version, name: name}) when is_binary(version),
    do: if(name, do: "Release #{version}: #{name}", else: "Release #{version}")

  def label(%{number: number, name: nil}), do: "Release #{number}"
  def label(%{number: number, name: name}), do: "Release #{number}: #{name}"

  @doc "Whether saves in `tenant_id` wait for a release."
  @spec control?(String.t() | nil) :: boolean()
  def control?(tenant_id) do
    is_binary(tenant_id) and
      SettingsCache.get_setting(tenant_id, :release_control, false) == true
  end

  @access_fields [:access_groups, :access_clients, :access_scopes]

  @doc """
  What callers of `pipeline` meet now when its saved access block
  (`Pipelines.Access`) is not yet live: `:saved` when the saved block is in
  force (release control off, or the live revision has the same block),
  `:not_released` when no active release holds the pipeline, so nothing of
  it runs, or `{:revision, number, block}` with the live revision's block
  (`access_groups`, `access_clients`, `access_scopes`). `:error` when
  the live revision cannot be read (logged).
  """
  @spec live_access(map()) ::
          :saved | :not_released | {:revision, pos_integer(), map()} | :error
  def live_access(%{tenant_id: tenant_id, id: id} = pipeline) do
    released = Map.get(pipeline, :released_revision)

    cond do
      not control?(tenant_id) -> :saved
      is_nil(released) -> :not_released
      released == Map.get(pipeline, :revision) -> :saved
      true -> live_block(tenant_id, id, released, access_block(pipeline))
    end
  end

  def live_access(_pipeline), do: :saved

  defp live_block(tenant_id, id, released, saved) do
    case Revisions.fetch_whole(tenant_id, id, released) do
      {:ok, live, _saved_at} ->
        case access_block(live) do
          ^saved -> :saved
          block -> {:revision, released, block}
        end

      {:error, error} ->
        Logger.error(
          "Failed to read released revision #{released} of pipeline #{id} for its access block: " <>
            inspect(error)
        )

        :error
    end
  end

  defp access_block(pipeline),
    do:
      Map.new(
        @access_fields,
        &{&1, Enum.map(Map.get(pipeline, &1) || [], fn v -> to_string(v) end)}
      )

  @doc """
  The pipelines everyone gets, in evaluation order: `{:ok, pipelines}` or
  `:error` (logged). A released revision that cannot be read fails the
  whole list: a list without it could skip an auth pipeline, and serving the
  candidate in its place would be a release nobody made. The engine then
  keeps the list it last served (`Engine`).

  With `environment_id`, what a named environment that runs Live's list gets:
  the same, but for what a migration says of that environment.
  """
  @spec live_pipelines(String.t(), String.t() | nil) :: {:ok, [Pipeline.t()]} | :error
  def live_pipelines(tenant_id, environment_id \\ nil) do
    # A migration's pipeline answers no client while another platform does. Not
    # knowing which those are fails the list, as an unreadable revision does.
    with {:ok, control?} <- release_control(tenant_id),
         {:ok, pipelines} <-
           if(control?, do: released_pipelines(tenant_id), else: candidate_pipelines(tenant_id)),
         do: MigrationUnit.without_held(pipelines, tenant_id, environment_id, true)
  end

  @doc "What a save adds to its message: that it is not live yet, or nothing."
  @spec save_note(String.t() | nil) :: String.t()
  def save_note(tenant_id) do
    if control?(tenant_id),
      do: " It is not live until it is released.",
      else: ""
  end

  @doc "The stored pipelines, enabled: `{:ok, pipelines}` or `:error` (logged)."
  @spec candidate_pipelines(String.t()) :: {:ok, [Pipeline.t()]} | :error
  def candidate_pipelines(tenant_id) do
    case Pipeline.list_enabled_pipelines_by_tenant(tenant_id,
           actor: SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        if refused_query?(error) do
          # The query was refused, not unanswered (an id that is no
          # tenant's): such a tenant has no pipelines, which is not a
          # failed read.
          Logger.warning("No pipelines for tenant #{tenant_id}: #{Exception.message(error)}")
          {:ok, []}
        else
          Logger.error("Failed to fetch pipelines for tenant #{tenant_id}: #{inspect(error)}")
          :error
        end
    end
  end

  # A read the database refused rather than failed to answer: every error
  # is the query's own (`Ash.Error.Query.*`, an id the filter cannot take),
  # none the data layer's (`Ash.Error.Invalid.Unavailable` is a lock that
  # could not be had, and shares the class). Such a read is "no rows";
  # anything else is a read that may succeed next time, and the engine
  # refuses the request meanwhile (`Engine.refuse_unread/3`).
  defp refused_query?(%Ash.Error.Invalid{errors: [_ | _] = errors}) do
    Enum.all?(errors, fn
      %module{} -> module |> Module.split() |> Enum.take(3) == ["Ash", "Error", "Query"]
      _other -> false
    end)
  end

  defp refused_query?(_error), do: false

  @doc """
  What one side of a comparison serves, for `ReleaseCompare`: `:live`,
  what everyone gets now (`live_pipelines/1`); `:saved`, what is stored
  (`candidate_pipelines/1`); `{:selected, ids}`, what a release of just
  those pipelines at their saved revisions would serve once activated
  (what is live with them over it, the set the Releases tab's Create
  release pins); or a release: a ready one as its activation
  would serve it now (what is live with its selection over it), an
  activated one as it served when it went live (its `items`, each read back at its revision, a pipeline deleted
  since included; disabled at that revision left out).

  `{:ok, pipelines, unreadable}`, in evaluation order, `unreadable` the ids
  of an activated release's pipelines no whole version holds (logged); or
  `:error` (logged).
  """
  @spec served(String.t(), :live | :saved | {:selected, [String.t()]} | PipelineRelease.t()) ::
          {:ok, [Pipeline.t()], [String.t()]} | :error
  def served(tenant_id, :live), do: with_none_unreadable(live_pipelines(tenant_id))
  def served(tenant_id, :saved), do: with_none_unreadable(candidate_pipelines(tenant_id))

  def served(tenant_id, {:selected, ids}) do
    with {:ok, rows} <- candidate_pipelines(tenant_id) do
      over =
        for row <- rows,
            to_string(row.id) in ids,
            into: %{},
            do: {to_string(row.id), row.revision}

      with_none_unreadable(released_pipelines(tenant_id, over))
    end
  end

  def served(tenant_id, %PipelineRelease{activated_at: nil, selection: selection}),
    do: with_none_unreadable(released_pipelines(tenant_id, selection || %{}))

  def served(tenant_id, %PipelineRelease{items: items, number: number}) do
    {pipelines, unreadable} =
      (items || %{})
      |> Enum.sort()
      |> Enum.reduce({[], []}, fn {id, revision}, {acc, unreadable} ->
        case Revisions.fetch_whole(tenant_id, id, revision) do
          {:ok, %{enabled: true} = pipeline, _saved_at} ->
            {[pipeline | acc], unreadable}

          {:ok, _disabled, _saved_at} ->
            {acc, unreadable}

          {:error, error} ->
            Logger.warning(
              "Release #{number} of tenant #{tenant_id}: revision #{revision} of pipeline " <>
                "#{id} cannot be read (#{inspect(error)}), left out of the comparison"
            )

            {acc, [id | unreadable]}
        end
      end)

    {:ok, Enum.sort_by(pipelines, &{&1.priority, &1.name}), Enum.reverse(unreadable)}
  end

  defp with_none_unreadable({:ok, pipelines}), do: {:ok, pipelines, []}
  defp with_none_unreadable(:error), do: :error

  @doc "A set run interpreted as its Call steps find it."
  @spec call_targets([map()], String.t()) :: map()
  def call_targets(pipelines, tenant_id), do: CallTargets.by_id_and_name(pipelines, tenant_id)

  defp release_control(tenant_id) do
    query = Tenant |> Ash.Query.filter(id == ^tenant_id) |> Ash.Query.select([:release_control])

    case Ash.read_one(query, authorize?: false) do
      {:ok, %{release_control: control}} ->
        {:ok, control == true}

      {:ok, nil} ->
        {:ok, false}

      {:error, error} ->
        # A refused query (an id that is no tenant's) reads as `{:ok, nil}`
        # does: no such tenant, not a failed read.
        if refused_query?(error) do
          {:ok, false}
        else
          Logger.error("Failed to read release control of tenant #{tenant_id}: #{inspect(error)}")

          :error
        end
    end
  end

  defp released_pipelines(tenant_id, over \\ %{}) do
    with {:ok, rows} <- candidate_pipelines(tenant_id) do
      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case released_state(%{row | released_revision: revision(row, over)}, tenant_id) do
          {:ok, %{enabled: true} = pipeline} -> {:cont, {:ok, [pipeline | acc]}}
          {:ok, _disabled_or_never_released} -> {:cont, {:ok, acc}}
          :error -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, pipelines} -> {:ok, Enum.sort_by(pipelines, &{&1.priority, &1.name})}
        :error -> :error
      end
    end
  end

  defp revision(row, over), do: Map.get(over, to_string(row.id), row.released_revision)

  defp released_state(%{released_revision: nil} = row, _tenant_id),
    do: {:ok, %{row | enabled: false}}

  defp released_state(%{revision: same, released_revision: same} = row, _tenant_id),
    do: {:ok, row}

  defp released_state(row, tenant_id) do
    case Revisions.fetch_whole(tenant_id, row.id, row.released_revision) do
      {:ok, pipeline, _saved_at} ->
        {:ok, pipeline}

      {:error, error} ->
        Logger.error(
          "Failed to read released revision #{row.released_revision} of pipeline #{row.id}: " <>
            inspect(error)
        )

        :error
    end
  end

  # ── Releasing ──────────────────────────────────────────────────────────

  @doc """
  A ready release: nothing live changes until `activate/3`. `opts`:
  `:pipeline_ids` (pinned at their current revision), or `:revisions`
  (pipeline id => revision), and `:name`, `:note`, `:imported_from`, and
  `:triggers` (pipeline id => trigger documents) in place of the saved
  ones, and `:api_versions` (API definition id => version) in place of
  the Active ones.
  """
  @spec create(String.t(), term(), keyword()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def create(tenant_id, actor, opts \\ []) do
    write_row(:prepare, tenant_id, actor, %{
      version: opts[:version],
      name: opts[:name],
      note: opts[:note],
      imported_from: opts[:imported_from],
      pipeline_ids: opts[:pipeline_ids],
      revisions: opts[:revisions],
      triggers: opts[:triggers],
      api_versions: opts[:api_versions]
    })
  end

  @doc """
  Makes a ready release live, over what is live now. Refused with
  `{:error, {:missing_variables, items}}` while a tenant variable its
  pipelines reference is missing here or of the other kind
  (`variable_check/1`): the steps would fail `unresolved_variable` on
  live traffic. It checks the tenant as it is now, so a variable deleted
  or renamed since the import counts too. Refused with `{:error,
  {:trigger_kinds, clashes}}` while a trigger it froze has the name of one
  here of the other kind (`Triggers.Transfer.kind_clashes/3`): a trigger
  keeps its kind, so writing it would fail after the pipelines went live.
  Refused with a guard's reason (`ActivationGuards`), such as `{:error,
  {:waits_for_yes, waits}}` while a pipeline is built against a request
  version that waits for a decider's yes, and with `{:error, {:goes_live,
  text}}` while what goes live with it may not (`GoesLive`): alert rules
  changed in a request's draft, which only a tenant admin makes live.
  """
  @spec activate(Tenant.t(), String.t(), term()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def activate(%Tenant{} = tenant, release_id, actor) do
    with {:ok, release} <- get(tenant.id, release_id, actor),
         :ok <- variables_ready(release),
         :ok <- triggers_ready(release),
         :ok <- guards_pass(release),
         :ok <- GoesLive.check(tenant.id, release.selection || %{}, nil, actor),
         {:ok, activated} <- change_release(release, :activate, actor) do
      follow_compiled(tenant.id)
      OverLimitNotices.release_activated(tenant.id, activated.items)
      {:ok, activated}
    end
  end

  # Other parts' checks on going live (`ActivationGuards`): a request
  # version that waits for a decider's yes holds its release back.
  defp guards_pass(%PipelineRelease{activated_at: %DateTime{}}), do: :ok

  defp guards_pass(release) do
    case ActivationGuards.check(
           release.tenant_id,
           Map.keys(release.selection || %{})
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Release #{release.number} of tenant #{release.tenant_id} not activated: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc """
  The tenant variables a release's pipelines reference
  (`Pipelines.VariableManifest`), each against the tenant now, with the
  plain values its file suggested when it was imported: `{:ok, items,
  unseen}`, `unseen` the steps that may read variables by a name nothing
  shows, or `{:error, reason}` (logged) when a pinned revision cannot be
  read. A ready release is read at its selection; an activated one at its
  `items`.
  """
  @spec variable_check(PipelineRelease.t()) ::
          {:ok, [VariableManifest.item()], [VariableManifest.place()]} | {:error, term()}
  def variable_check(%PipelineRelease{tenant_id: tenant_id} = release) do
    held = if release.activated_at, do: release.items, else: release.selection

    with {:ok, pipelines} <- held_pipelines(tenant_id, held || %{}) do
      manifest = pipelines |> with_triggers(release.pinned_triggers) |> VariableManifest.of()
      items = VariableManifest.check(manifest, tenant_id, suggestions(release))
      {:ok, items, manifest.unseen}
    end
  end

  # The triggers the release froze, by pipeline, for the manifest to read
  # their variables too.
  defp with_triggers(pipelines, %{} = pinned) do
    Enum.map(pipelines, fn pipeline ->
      Map.put(pipeline, :triggers, Map.get(pinned, to_string(pipeline.id), []))
    end)
  end

  defp with_triggers(pipelines, _none), do: pipelines

  defp suggestions(%{imported_from: %{"variable_suggestions" => %{} = suggestions}}),
    do: for({name, value} <- suggestions, is_binary(value), into: %{}, do: {name, value})

  defp suggestions(_release), do: %{}

  defp held_pipelines(tenant_id, held) do
    Enum.reduce_while(held, {:ok, []}, fn {id, revision}, {:ok, acc} ->
      case Revisions.fetch_whole(tenant_id, id, revision) do
        {:ok, pipeline, _saved_at} ->
          {:cont, {:ok, [pipeline | acc]}}

        {:error, error} ->
          Logger.error(
            "Failed to read pipeline #{id} at revision #{revision} for its variables: " <>
              inspect(error)
          )

          {:halt, {:error, error}}
      end
    end)
  end

  # An activated release is refused by `change_release/3` for that; its
  # variables are not the reason.
  defp variables_ready(%PipelineRelease{activated_at: %DateTime{}}), do: :ok

  defp variables_ready(release) do
    with {:ok, items, _unseen} <- variable_check(release) do
      case VariableManifest.missing(items) do
        [] ->
          :ok

        missing ->
          Logger.warning(
            "Release #{release.number} of tenant #{release.tenant_id} not activated: it " <>
              VariableManifest.missing_text(missing)
          )

          {:error, {:missing_variables, missing}}
      end
    end
  end

  defp triggers_ready(%PipelineRelease{activated_at: %DateTime{}}), do: :ok

  defp triggers_ready(release) do
    pinned = release.pinned_triggers || %{}
    ids = Map.keys(release.selection || %{})

    case Transfer.kind_clashes(pinned, ids, release.tenant_id) do
      [] ->
        :ok

      clashes ->
        Logger.warning(
          "Release #{release.number} of tenant #{release.tenant_id} not activated: " <>
            Transfer.clash_text(clashes)
        )

        {:error, {:trigger_kinds, clashes}}
    end
  end

  @doc """
  Changes what a ready release holds: `:add`, pipeline ids pinned at their
  current revision (one held already moves to it), `:revisions`, pipeline
  id => the exact revision to hold, `:remove`, ids taken out. Refused on an
  activated release or one left empty.
  """
  @spec change_selection(String.t(), String.t(), term(), keyword()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def change_selection(tenant_id, release_id, actor, opts) do
    with {:ok, release} <- get(tenant_id, release_id, actor) do
      release
      |> Ash.Changeset.for_update(
        :change_selection,
        %{add: opts[:add] || [], remove: opts[:remove] || [], revisions: opts[:revisions] || %{}},
        actor: actor,
        tenant: tenant_id
      )
      |> Ash.update()
      |> tap(fn
        {:error, error} ->
          Logger.error("Failed to change what release #{release_id} holds: #{inspect(error)}")

        _changed ->
          :ok
      end)
    end
  end

  @doc """
  Takes some of a pipeline's changes out of a ready release and keeps them
  saved. A release holds whole revisions, so this makes two saves of the
  pipeline, as `actor`, in one transaction: the revision the release holds
  with `picks` (`ChangeRevert`'s names) put back as what is live has them,
  which the release then holds; then the pipeline as it was saved, so what
  is saved is unchanged and differs from the release by just those changes.

  With release control on, so neither save goes live. `{:ok, release}` or
  `{:error, reason}`, logged.
  """
  @spec leave_out(String.t(), String.t(), String.t(), [String.t()], term()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def leave_out(tenant_id, release_id, pipeline_id, picks, actor) do
    Repo.transaction(fn ->
      with {:ok, release} <- get(tenant_id, release_id, actor),
           :ok <- leave_out_allowed(tenant_id, release),
           {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id),
           {:ok, held} <- held_revision(tenant_id, release, pipeline),
           {:ok, live} <- live_revision(tenant_id, pipeline),
           {:ok, attrs} <- ChangeRevert.revert(live, held, picks),
           {:ok, without} <- save(pipeline, attrs, actor, tenant_id),
           {:ok, _as_saved} <-
             save(without, Map.take(pipeline, Map.keys(attrs)), actor, tenant_id),
           {:ok, release} <-
             change_selection(tenant_id, release_id, actor,
               revisions: %{without.id => without.revision}
             ) do
        release
      else
        {:error, error} -> Repo.rollback(error)
      end
    end)
    |> tap(fn
      {:error, error} ->
        Logger.error(
          "Failed to take #{inspect(picks)} of pipeline #{pipeline_id} out of release " <>
            "#{release_id}: #{inspect(error)}"
        )

      _ok ->
        :ok
    end)
  end

  defp save(pipeline, attrs, actor, tenant_id) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant_id)
    |> Ash.update()
  end

  defp leave_out_allowed(tenant_id, %PipelineRelease{activated_at: nil}) do
    if control?(tenant_id), do: :ok, else: {:error, :release_control_off}
  end

  defp leave_out_allowed(_tenant_id, _activated), do: {:error, :release_not_ready}

  # The pipeline as the release holds it: the row when that is its latest
  # save, else the revision read back.
  defp held_revision(tenant_id, %{selection: selection}, pipeline) do
    case Map.get(selection || %{}, to_string(pipeline.id)) do
      nil ->
        {:error, :not_held}

      revision when revision == pipeline.revision ->
        {:ok, pipeline}

      revision ->
        case Revisions.fetch_whole(tenant_id, pipeline.id, revision) do
          {:ok, held, _saved_at} -> {:ok, held}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp live_revision(_tenant_id, %{released_revision: nil}), do: {:error, :never_released}

  defp live_revision(tenant_id, pipeline) do
    case Revisions.fetch_whole(tenant_id, pipeline.id, pipeline.released_revision) do
      {:ok, live, _saved_at} -> {:ok, live}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Deletes a ready release."
  @spec discard(Tenant.t(), String.t(), term()) :: :ok | {:error, term()}
  def discard(%Tenant{} = tenant, release_id, actor) do
    with {:ok, release} <- get(tenant.id, release_id, actor) do
      destroy_release(release, actor)
    end
  end

  @doc "Goes back to an earlier release: a new release with its set."
  @spec roll_back(String.t(), String.t(), term(), keyword()) ::
          {:ok, PipelineRelease.t()} | {:error, term()}
  def roll_back(tenant_id, release_id, actor, opts \\ []) do
    write(tenant_id, actor, %{
      name: opts[:name],
      note: opts[:note],
      from_release_id: release_id
    })
  end

  @doc "One release of the tenant."
  @spec get(String.t(), String.t(), term()) :: {:ok, PipelineRelease.t()} | {:error, term()}
  def get(tenant_id, release_id, actor) do
    case Ash.get(PipelineRelease, release_id, actor: actor, tenant: tenant_id) do
      {:ok, release} ->
        {:ok, release}

      {:error, error} ->
        Logger.error("Failed to read release #{release_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp change_release(release, action, actor) do
    release
    |> Ash.Changeset.for_update(action, %{}, actor: actor, tenant: release.tenant_id)
    |> Ash.update()
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to #{action} release #{release.id}: #{inspect(error)}")

      _changed ->
        :ok
    end)
  end

  defp destroy_release(release, actor) do
    result =
      release
      |> Ash.Changeset.for_destroy(:discard, %{}, actor: actor, tenant: release.tenant_id)
      |> Ash.destroy()

    case result do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error("Failed to delete release #{release.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp write(tenant_id, actor, input) do
    with {:ok, release} <- create_release(tenant_id, actor, input) do
      follow_compiled(tenant_id)
      {:ok, release}
    end
  end

  @doc """
  Takes a tenant that serves a compiled version to interpreted, and
  compiles again from what is released. An active compiled version holds
  the set it was built from, so a release (or a plugin turned on or off,
  `PluginSwitches`) would not reach traffic. The tenant goes interpreted,
  which serves the change from the next request, and a compile brings it
  back (`compile_tenant/2` activates what it builds). Without the compile
  licence it stays interpreted. A version pinned on a client is that
  client's own choice and is left alone.
  """
  @spec follow_compiled(String.t()) :: :ok
  def follow_compiled(tenant_id) do
    case active_compiled_version(tenant_id) do
      nil ->
        :ok

      version ->
        case Storage.set_active_version(tenant_id, nil) do
          {:ok, _status} ->
            Phoenix.PubSub.broadcast(
              Alternera.PubSub,
              "pipelines:releases",
              {:pipelines_released, tenant_id, node()}
            )

            recompile(tenant_id)

          {:error, error} ->
            Logger.error(
              "A release of tenant #{tenant_id} left compiled version #{version} active: " <>
                inspect(error)
            )
        end
    end
  end

  defp recompile(tenant_id) do
    case CompilationSupervisor.compile_tenant(tenant_id) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning("Tenant #{tenant_id} stays interpreted: #{inspect(error)}")
    end
  end

  defp active_compiled_version(tenant_id) do
    case Storage.get_compilation_status(tenant_id) do
      {:ok, %{active_version: version}} when is_integer(version) -> version
      _none -> nil
    end
  end

  @doc """
  Whether `pipelines`, the maps a compile took, are still what is released:
  a compile that started before a release must not activate. Always true
  with release control off, where a compile takes what is stored.
  """
  @spec compiled_current?(String.t(), [map()]) :: boolean()
  def compiled_current?(tenant_id, pipelines) do
    case {release_control(tenant_id), live_pipelines(tenant_id)} do
      {{:ok, true}, {:ok, live}} ->
        Map.new(live, &{to_string(&1.id), &1.revision}) ==
          Map.new(pipelines, &{to_string(&1["id"]), &1["revision"]})

      {{:ok, false}, _live} ->
        true

      # Unread (logged) is not current: going round again reads the set
      # afresh, and stops there if it still cannot be read.
      _unread ->
        false
    end
  end

  # What the tenant serves today where that is not what is stored: the
  # revisions its active compiled version was built from.
  defp served_revisions(tenant_id) do
    with version when is_integer(version) <- active_compiled_version(tenant_id),
         {:ok, [%{metadata: metadata}]} <-
           CompiledModule.get_module_by_version(tenant_id, version,
             actor: SystemActor.new(),
             tenant: tenant_id
           ),
         %{} = revisions <- metadata["pipeline_revisions"] || metadata[:pipeline_revisions] do
      revisions
    else
      nil ->
        nil

      other ->
        Logger.warning(
          "Compiled version of tenant #{tenant_id} names no revisions (#{inspect(other)}); " <>
            "releasing what is stored"
        )

        nil
    end
  end

  defp create_release(tenant_id, actor, input), do: write_row(:release, tenant_id, actor, input)

  defp write_row(action, tenant_id, actor, input) do
    params =
      input
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put(:tenant_id, tenant_id)

    PipelineRelease
    |> Ash.Changeset.for_create(action, params, actor: actor, tenant: tenant_id)
    |> Ash.create()
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to #{action} pipelines of tenant #{tenant_id}: #{inspect(error)}")

      _released ->
        :ok
    end)
  end

  @doc "The tenant's releases, newest first."
  @spec list(String.t(), term()) :: {:ok, [PipelineRelease.t()]} | {:error, term()}
  def list(tenant_id, actor) do
    PipelineRelease
    |> Ash.Query.sort(number: :desc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to list releases of tenant #{tenant_id}: #{inspect(error)}")

      _listed ->
        :ok
    end)
  end

  @doc """
  Every pipeline of the tenant with what it calls, for
  `calls_outside/2`: `%{id => %{pipeline: pipeline, calls: ids}}`.
  """
  @spec call_graph(String.t(), term()) :: {:ok, map()} | {:error, term()}
  def call_graph(tenant_id, actor) do
    case Ash.read(Pipeline, actor: actor, tenant: tenant_id) do
      {:ok, pipelines} ->
        {:ok,
         Map.new(pipelines, fn pipeline ->
           {to_string(pipeline.id),
            %{
              pipeline: Map.take(pipeline, [:id, :name, :revision, :released_revision]),
              calls: CallTargets.called_ids(pipeline)
            }}
         end)}

      {:error, error} ->
        Logger.error("Failed to read the calls of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  What the chosen pipelines call that is not chosen, each called pipeline
  once: `[%{called: pipeline, by: [name]}]`, by name. A release runs such a
  call against what is live, and its file does not hold the pipeline. A call
  to a pipeline that no longer exists is left to the editor, which marks it.
  """
  @spec calls_outside(map(), Enumerable.t()) :: [map()]
  def calls_outside(graph, chosen) do
    chosen = MapSet.new(chosen, &to_string/1)

    chosen
    |> Enum.flat_map(fn id ->
      case Map.get(graph, id) do
        nil -> []
        %{pipeline: caller, calls: calls} -> Enum.map(calls, &{&1, caller.name})
      end
    end)
    |> Enum.reject(fn {id, _caller} ->
      MapSet.member?(chosen, id) or not is_map_key(graph, id)
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {id, callers} ->
      %{called: graph[id].pipeline, by: Enum.sort(callers)}
    end)
    |> Enum.sort_by(& &1.called.name)
  end

  @doc "The tenant's pipelines whose stored revision is not the released one."
  @spec unreleased(String.t(), term()) :: {:ok, [Pipeline.t()]} | {:error, term()}
  def unreleased(tenant_id, actor) do
    Pipeline
    |> Ash.Query.filter(is_nil(released_revision) or revision != released_revision)
    |> Ash.Query.sort(name: :asc)
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> tap(fn
      {:error, error} ->
        Logger.error("Failed to list unreleased pipelines of #{tenant_id}: #{inspect(error)}")

      _listed ->
        :ok
    end)
  end

  # ── The switch ─────────────────────────────────────────────────────────

  @doc """
  Turns release control on: what the tenant serves now is released first,
  so nothing changes for traffic at the moment of the switch. That is what
  is stored, or on a compiled tenant the revisions its active version holds.
  Refused while the tenant has the Releases feature off.
  """
  @spec turn_on(Tenant.t(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def turn_on(%Tenant{} = tenant, actor) do
    input = %{name: "Release control turned on", revisions: served_revisions(tenant.id)}

    with :ok <- feature_on(tenant.id),
         {:ok, _release} <- create_release(tenant.id, actor, input) do
      set_control(tenant, true, actor)
    end
  end

  @doc """
  Turns release control off: what is stored goes live, unreleased changes
  included.
  """
  @spec turn_off(Tenant.t(), term()) :: {:ok, Tenant.t()} | {:error, term()}
  def turn_off(%Tenant{} = tenant, actor), do: set_control(tenant, false, actor)

  @doc "`:ok`, or a refusal while the tenant has the Releases feature off."
  @spec feature_on(String.t()) :: :ok | {:error, Exception.t()}
  def feature_on(tenant_id) do
    if TenantFeatures.off?(tenant_id, :releases) do
      Logger.warning("Tenant #{tenant_id} has Releases turned off: nothing was changed")

      {:error, feature_off_error()}
    else
      :ok
    end
  end

  @doc "The refusal of `feature_on/1`."
  @spec feature_off_error() :: Exception.t()
  def feature_off_error do
    Ash.Error.to_error_class(
      InvalidArgument.exception(
        field: :release_control,
        message: "Releases is turned off for this tenant, on its Features page"
      )
    )
  end

  defp set_control(tenant, control, actor) do
    update_tenant(tenant, :set_release_control, %{release_control: control}, actor)
  end

  defp update_tenant(tenant, action, params, actor) do
    result =
      tenant
      |> Ash.Changeset.for_update(action, params, actor: actor)
      |> Ash.update()

    case result do
      {:ok, updated} ->
        refresh_settings(updated)

      {:error, error} ->
        Logger.error("Failed to #{action} of tenant #{tenant.id}: #{inspect(error)}")
        {:error, error}
    end
  end

  # `updated` is the caller's struct with this change on it: a page holds one
  # from when it loaded, and caching that would put back a switch someone
  # flipped since. The cache takes the row as it is now.
  defp refresh_settings(updated) do
    case Ash.get(Tenant, updated.id, authorize?: false) do
      {:ok, fresh} ->
        SettingsCache.update_tenant_settings_sync(fresh.id, fresh)

        # The settings first: the other nodes' engines take these in order,
        # and a request after the clear must find them.
        Phoenix.PubSub.broadcast(
          Alternera.PubSub,
          "pipelines:releases",
          {:release_settings_changed, fresh.id, node()}
        )

        ClearCacheAfterChange.announce(fresh.id)
        {:ok, fresh}

      {:error, error} ->
        Logger.error("Failed to read tenant #{updated.id} back: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Reads the tenant's settings into this node's `SettingsCache`, for a change
  of them made on another node. `control?/1` reads that cache per request, so a switch must not wait for its reload.
  """
  @spec reload_settings(String.t()) :: :ok | {:error, term()}
  def reload_settings(tenant_id) do
    case Ash.get(Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

      {:error, error} ->
        Logger.error("Failed to reload settings of tenant #{tenant_id}: #{inspect(error)}")
        {:error, error}
    end
  end
end
