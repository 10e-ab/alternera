defmodule Alternera.Pipelines.EnvironmentReleases do
  @moduledoc """
  The pipelines a named environment's requests run, and releases made live
  in one (docs/ENVIRONMENTS_DESIGN.md, step 4a).

  A request runs in the environment the door put on its `auth_info`
  (`Pipelines.TenantVars.environment/1`). What it runs follows the
  environment's `source` (`Testing.Environment`, read with its settings by
  `Pipelines.EnvironmentSettings.source/1`):

    * `:saves`: every pipeline as saved, as a release preview gets it;
    * `:releases`: the set of its newest activation
      (`PipelineReleaseActivation`), or, until a release is made live in
      it, what the tenant's default environment serves;
    * no environment, or no `environments` licence: the default
      environment, the tenant's live set (`Releases.live_pipelines/1`).

  `activate/4` makes a release live in one environment: its selection over
  what the environment serves now, as `Changes.ApplyRelease` does for the
  default one, so releases made side by side do not undo each other.
  Going back (`roll_back/4`) is one more activation with the set an earlier
  one served. Neither touches the default environment, its triggers or its
  compiled set. The engine serves an environment's set interpreted, its
  Call steps finding their callees in the same set (`Pipelines.Engine`).
  """

  require Logger

  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.DraftLinks
  alias Alternera.Pipelines.Changes.ApplyRelease
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.PipelineReleaseActivation
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ecto.Adapters.SQL

  require Ash.Query

  @typedoc "What a request's environment serves (`served/1`)."
  @type served :: :default | :saves | {:releases, String.t()}

  @typedoc """
  An environment's active release as its traffic reads it: the release
  (its pins), with the API versions and the cutoff recorded when it went
  live in the environment, and the set it serves.
  """
  @type active :: %{
          activation: PipelineReleaseActivation.t(),
          release: PipelineRelease.t(),
          items: %{String.t() => pos_integer()}
        }

  @doc "What the environment `request` runs in serves (see the moduledoc)."
  @spec served(map() | nil) :: served()
  def served(request) do
    case TenantVars.environment(request) do
      nil ->
        :default

      environment_id ->
        case EnvironmentSettings.source(environment_id) do
          :saves -> :saves
          :releases -> {:releases, environment_id}
          nil -> :default
        end
    end
  end

  @doc """
  The release last made live in environment `environment_id`: `{:ok,
  active}`, `{:ok, nil}` before any, or `:error` (logged).
  """
  @spec active(String.t(), String.t()) :: {:ok, active() | nil} | :error
  def active(tenant_id, environment_id) do
    PipelineReleaseActivation
    |> Ash.Query.filter(tenant_id == ^tenant_id and environment_id == ^environment_id)
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.load(:release)
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, activation} ->
        {:ok, as_active(activation)}

      {:error, error} ->
        Logger.error(
          "Failed to read the active release of environment #{environment_id} " <>
            "of tenant #{tenant_id}: #{inspect(error)}"
        )

        :error
    end
  end

  # The release as its traffic in the environment reads it
  # (`SchemaRegistry`'s `{:release, release}` source): its pins, with the
  # API versions and the cutoff the activation recorded.
  defp as_active(activation) do
    release = %{
      activation.release
      | api_versions: activation.api_versions,
        api_releases_as_of: activation.api_releases_as_of
    }

    %{activation: activation, release: release, items: activation.items}
  end

  @doc """
  The pipelines `active` serves, in evaluation order, each read back at its
  revision (a pipeline disabled at it left out): `{:ok, pipelines}`, or
  `:error` (logged) when one cannot be read: a set without it could skip an
  auth pipeline, so the environment's requests are refused instead.
  """
  @spec pipelines(String.t(), active()) :: {:ok, [map()]} | :error
  def pipelines(tenant_id, %{items: items}) do
    items
    |> Enum.sort()
    |> Enum.reduce_while({:ok, []}, fn {id, revision}, {:ok, acc} ->
      case Revisions.fetch_whole(tenant_id, id, revision) do
        {:ok, %{enabled: true} = pipeline, _saved_at} ->
          {:cont, {:ok, [pipeline | acc]}}

        {:ok, _disabled, _saved_at} ->
          {:cont, {:ok, acc}}

        {:error, error} ->
          Logger.error(
            "Failed to read revision #{revision} of pipeline #{id} for an environment of " <>
              "tenant #{tenant_id}: #{inspect(error)}"
          )

          {:halt, :error}
      end
    end)
    |> case do
      {:ok, pipelines} -> {:ok, Enum.sort_by(pipelines, &{&1.priority, &1.name})}
      :error -> :error
    end
  end

  @doc """
  Makes release `release_id` live in environment `environment_id`: its
  selection over what the environment serves now. Refused with `{:error,
  :not_releases}` for an environment that follows saves, and with
  `{:error, {:missing_variables, items}}` while a variable its pipelines
  reference is missing (`Releases.variable_check/1`). `{:ok, activation}`.
  """
  @spec activate(String.t(), String.t(), String.t(), term()) ::
          {:ok, PipelineReleaseActivation.t()} | {:error, term()}
  def activate(tenant_id, release_id, environment_id, actor) do
    with :ok <- takes_releases(tenant_id, environment_id),
         {:ok, release} <- Releases.get(tenant_id, release_id, actor),
         :ok <- variables_ready(release) do
      record(tenant_id, environment_id, actor, release, fn base ->
        with {:ok, items} <- over(base, release.selection || %{}, tenant_id),
             {:ok, versions} <- recorded_versions(release),
             :ok <- DraftLinks.check(tenant_id, release.selection || %{}, versions) do
          {:ok, items, versions, DateTime.utc_now()}
        end
      end)
    end
  end

  @doc """
  Goes back, in environment `environment_id`, to the set release
  `release_id` served there when it was last made live in it: one more
  activation of it, with that activation's API versions and cutoff, so
  API definition releases made since do not count. A pipeline deleted
  since is left out. `{:error, :never_active_here}` for a release that
  never was.
  """
  @spec roll_back(String.t(), String.t(), String.t(), term()) ::
          {:ok, PipelineReleaseActivation.t()} | {:error, term()}
  def roll_back(tenant_id, release_id, environment_id, actor) do
    with :ok <- takes_releases(tenant_id, environment_id),
         {:ok, release} <- Releases.get(tenant_id, release_id, actor) do
      record(tenant_id, environment_id, actor, release, fn _base ->
        case earlier(tenant_id, release_id, environment_id) do
          {:ok, nil} ->
            {:error, :never_active_here}

          {:ok, earlier} ->
            with {:ok, items} <- over(earlier.items, %{}, tenant_id) do
              {:ok, items, earlier.api_versions, earlier.api_releases_as_of}
            end

          :error ->
            {:error, :unread}
        end
      end)
    end
  end

  @doc """
  `:ok` when release `release_id` was never made live in a named
  environment, else `{:error, :live_in_environment}`: discarding it would
  take its activations with it (`Changes.GuardDiscard`).
  """
  @spec never_live(String.t()) :: :ok | {:error, term()}
  def never_live(release_id) do
    case SQL.query(
           Repo,
           "SELECT 1 FROM pipeline_release_activations WHERE release_id = $1 LIMIT 1",
           [Ecto.UUID.dump!(release_id)]
         ) do
      {:ok, %{rows: []}} ->
        :ok

      {:ok, _rows} ->
        {:error, :live_in_environment}

      {:error, error} ->
        Logger.error("Failed to read release #{release_id}'s activations: #{inspect(error)}")
        {:error, error}
    end
  end

  defp takes_releases(tenant_id, environment_id) do
    case SQL.query(Repo, "SELECT source FROM environments WHERE id = $1 AND tenant_id = $2", [
           Ecto.UUID.dump!(environment_id),
           Ecto.UUID.dump!(tenant_id)
         ]) do
      {:ok, %{rows: [["releases"]]}} ->
        :ok

      {:ok, %{rows: [[_saves]]}} ->
        {:error, :not_releases}

      {:ok, %{rows: []}} ->
        {:error, :environment_not_found}

      {:error, error} ->
        Logger.error("Failed to read environment #{environment_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp variables_ready(release) do
    with {:ok, items, _unseen} <- Releases.variable_check(release) do
      case VariableManifest.missing(items) do
        [] ->
          :ok

        missing ->
          Logger.warning(
            "Release #{release.number} of tenant #{release.tenant_id} not made live in an " <>
              "environment: it " <> VariableManifest.missing_text(missing)
          )

          {:error, {:missing_variables, missing}}
      end
    end
  end

  # Under the tenant's release lock, so two activations read the same base
  # one after the other: `set` gets what the environment serves now and
  # answers the set it will serve, its API versions and their cutoff
  # (`Versions.cutoff/2`).
  defp record(tenant_id, environment_id, actor, release, set) do
    Repo.transaction(fn ->
      with :ok <- ApplyRelease.lock(tenant_id),
           {:ok, base} <- serving(tenant_id, environment_id),
           {:ok, items, versions, cutoff} <- set.(base),
           :ok <- Revisions.pin(tenant_id, items),
           {:ok, activation} <-
             insert(tenant_id, environment_id, actor, release, {items, versions, cutoff}) do
        activation
      else
        {:error, error} -> Repo.rollback(error)
        :error -> Repo.rollback(:unread)
      end
    end)
    |> case do
      {:ok, activation} ->
        # Every node's lists of the tenant, so the environment's next
        # request reads its new set (`Engine`, `Pipelines.Cache.clear/2`).
        ClearCacheAfterChange.announce(tenant_id)
        {:ok, activation}

      {:error, error} ->
        Logger.error(
          "Release #{release.number} of tenant #{tenant_id} not made live in environment " <>
            "#{environment_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp insert(tenant_id, environment_id, actor, release, {items, versions, cutoff}) do
    PipelineReleaseActivation
    |> Ash.Changeset.for_create(
      :record,
      %{
        tenant_id: tenant_id,
        release_id: release.id,
        environment_id: environment_id,
        items: items,
        api_versions: versions,
        api_releases_as_of: cutoff,
        activated_by_id: actor_id(actor)
      },
      actor: actor,
      tenant: tenant_id
    )
    |> Ash.create()
  end

  defp actor_id(%{id: id}) when is_binary(id), do: id
  defp actor_id(_actor), do: nil

  # What the environment serves now, pipeline id => revision: its newest
  # activation's set, or the default environment's.
  defp serving(tenant_id, environment_id) do
    case active(tenant_id, environment_id) do
      {:ok, %{items: items}} -> {:ok, items}
      {:ok, nil} -> default_set(tenant_id)
      :error -> {:error, :unread}
    end
  end

  defp default_set(tenant_id) do
    released? = Releases.control?(tenant_id)

    with {:ok, rows} <- pipeline_rows(tenant_id) do
      set =
        for [id, revision, released] <- rows,
            live = if(released?, do: released, else: revision),
            live != nil,
            into: %{},
            do: {id, live}

      {:ok, set}
    end
  end

  # `selection` over `base`; a pipeline deleted since has no row to serve.
  defp over(base, selection, tenant_id) do
    with {:ok, rows} <- pipeline_rows(tenant_id) do
      {:ok,
       Enum.reduce(rows, %{}, fn [id, _revision, _released], acc ->
         case Map.get(selection, id, Map.get(base, id)) do
           nil -> acc
           revision -> Map.put(acc, id, revision)
         end
       end)}
    end
  end

  defp pipeline_rows(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id::text, revision, released_revision FROM pipelines WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, error} -> {:error, error}
    end
  end

  # The versions the release recorded; one made before releases recorded
  # them takes the Active versions now.
  defp recorded_versions(%PipelineRelease{api_versions: %{} = versions}), do: {:ok, versions}

  defp recorded_versions(%PipelineRelease{tenant_id: tenant_id}) do
    case ApiVersions.active(tenant_id) do
      {:ok, versions} -> {:ok, versions}
      :error -> {:error, :api_versions_unread}
    end
  end

  defp earlier(tenant_id, release_id, environment_id) do
    PipelineReleaseActivation
    |> Ash.Query.filter(
      tenant_id == ^tenant_id and environment_id == ^environment_id and
        release_id == ^release_id
    )
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, found} ->
        {:ok, found}

      {:error, error} ->
        Logger.error("Failed to read release #{release_id}'s activations: #{inspect(error)}")
        :error
    end
  end
end
