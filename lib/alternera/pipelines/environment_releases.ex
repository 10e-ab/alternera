defmodule Alternera.Pipelines.EnvironmentReleases do
  @moduledoc """
  The pipelines a named environment's requests run, and releases made live
  in one (docs/ENVIRONMENTS_DESIGN.md, step 4a).

  A request runs in the environment the door put on its `auth_info`
  (`Pipelines.TenantVars.environment/1`). What it runs follows the
  environment's `source` (`Testing.Environment`, read with its settings by
  `Pipelines.EnvironmentSettings.source/1`):

    * `:saves`: every pipeline as saved;
    * `:releases`: the set of its newest activation
      (`PipelineReleaseActivation`), or, until a release is made live in
      it, what the tenant's default environment serves;
    * no environment, or no `environments` licence: the default
      environment, the tenant's live set (`Releases.live_pipelines/1`).

  `overview/1` is what every environment runs, in the tenant's order with
  the default environment last, as "Live": its requests are the ones in no
  environment, which on one machine is production traffic. `promote/3`
  makes a release live in the next environment after the furthest one it
  is live in; `promote_pipeline/4` makes a release of one pipeline, at the
  revision one environment runs, and promotes it from there. The order
  guides and never blocks: `activate/4` reaches any environment.

  `activate/4` makes a release live in one environment: its selection over
  what the environment serves now, as `Changes.ApplyRelease` does for the
  default one, so releases made side by side do not undo each other.
  Going back (`roll_back/4`) is one more activation with the set an earlier
  one served. Neither touches the default environment, its triggers or its
  compiled set. Each starts a compile of the environment's new set
  (`Pipelines.EnvironmentCompiles`); the engine serves the set interpreted
  until it is compiled, its Call steps finding their callees in the same
  set either way (`Pipelines.Engine`). Each also writes the release to the git
  branch of the environment after it, when that one has a branch
  (`Pipelines.EnvironmentGit`).
  """

  require Logger

  alias Alternera.Licensing
  alias Alternera.Pipelines.ActivationGuards
  alias Alternera.Pipelines.ApiDefinitions.ApiVersions
  alias Alternera.Pipelines.ApiDefinitions.DraftLinks
  alias Alternera.Pipelines.Changes.ApplyRelease
  alias Alternera.Pipelines.Changes.ClearCacheAfterChange
  alias Alternera.Pipelines.EnvironmentCompiles
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.GoesLive
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.PipelineReleaseActivation
  alias Alternera.Pipelines.Releases
  alias Alternera.Pipelines.Revisions
  alias Alternera.Pipelines.TenantVars
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Ecto.Adapters.SQL

  require Ash.Query

  @typedoc "What a request's environment serves (`served/1`)."
  @type served :: :default | {:saves, String.t()} | {:releases, String.t()}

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

  @typedoc """
  One environment as `overview/1` answers it. `key` is the environment's id,
  or `:default` for the default environment (requests in none). `source`
  is `:saves`, `:releases` or, for the default environment, `:default`.
  `release` is the release it serves (nil for one that follows saves, or
  before any release went live), `follows_default` true for an
  environment that takes releases and has had none made live in it yet,
  which serves the default environment's set. `items` is what it runs,
  pipeline id => revision.

  `location` is `:local` (runs here) or `:remote`, and `branch` its git
  branch. `git` is how its newest release was written to the next
  environment's branch, `write_back` how it was written to its own (a
  hotfix going back, or for a remote environment the release sent to it),
  and `git_read` what was last read from its own branch. `baseline`, for
  an environment that runs here and has a branch, is what that branch last
  held of each pipeline (`branch_baselines/2`): a pipeline saved past it
  was edited here. Nil for the others, and before anything came from or
  went to the branch.

  A remote environment with a branch shows what is on that branch, not
  what it runs: `release` is the newer of the last release written to it
  from here and the one the poll last saw on it when known here,
  `activated_at` when that happened, and `items` that release's
  selection, or, for a release made elsewhere, what earlier releases on
  the branch carried of each pipeline. `elsewhere` is the `release.yaml` header
  (`version`, `name`, `number`, `source`, `exported_at`) of a release on
  it made on another installation and not taken in, nil otherwise.
  """
  @type column :: %{
          key: String.t() | :default,
          name: String.t(),
          color: String.t() | nil,
          source: :saves | :releases | :default,
          release: PipelineRelease.t() | nil,
          activated_at: DateTime.t() | nil,
          follows_default: boolean(),
          items: %{String.t() => pos_integer()},
          compile: compile() | nil,
          git: git() | nil,
          write_back: git() | nil,
          git_read: git_read() | nil,
          location: :local | :remote,
          branch: String.t() | nil,
          elsewhere: map() | nil,
          baseline: %{String.t() => pos_integer()} | nil
        }

  @typedoc """
  How a named environment that takes releases runs its own release
  (`EnvironmentCompiles`): nil state before any compile (interpreted),
  `:compiling`, `:compiled` with its version, or `:failed` with why.
  """
  @type compile :: %{
          state: :compiling | :compiled | :failed | nil,
          version: pos_integer() | nil,
          error: String.t() | nil
        }

  @typedoc """
  How a named environment's newest release was written to the git branch
  of the environment after it (`EnvironmentGit`): nil state when there was
  none to write to, `:writing`, `:written` with the commit, or `:failed`
  with why.
  """
  @type git :: %{
          state: :writing | :written | :failed | nil,
          branch: String.t() | nil,
          commit: String.t() | nil,
          error: String.t() | nil
        }

  @typedoc """
  What this installation last read from the branch of a named environment
  (`EnvironmentGitPoll`, `EnvironmentGitRead`): the commit and what came
  of it. For one that runs here `:imported` (with the release's id, and
  `error` when it was not made live on arrival), `:skipped`, `:held` with
  the reason as `error` (release control off, an environment that follows
  saves), or `:failed` with why; for a remote one `:seen`, with the
  release's id when it is known here, else its `release_info`. Nil before
  any read of its branch now.
  """
  @type git_read :: %{
          state: :imported | :skipped | :held | :failed | :seen,
          branch: String.t(),
          commit: String.t(),
          release_id: String.t() | nil,
          error: String.t() | nil,
          replaced: [String.t()],
          release_info: map() | nil,
          read_at: DateTime.t()
        }

  @default_name "Live"

  @doc """
  What each environment runs, in the tenant's order, the default
  environment last: `{:ok, columns}` or `:error` (logged). Without the
  `environments` licence only the default environment.
  """
  @spec overview(String.t()) :: {:ok, [column()]} | :error
  def overview(tenant_id) do
    with {:ok, environments} <- named_environments(tenant_id),
         {:ok, carried} <- named_baselines(tenant_id, environments),
         {:ok, written} <- named_written(tenant_id, environments),
         {:ok, newest} <- newest_activations(tenant_id),
         {:ok, default} <- default_column(tenant_id),
         {:ok, saved} <- saved_set(tenant_id),
         {:ok, releases} <-
           releases_by_id(tenant_id, release_ids(newest, written, environments)) do
      by_environment = Map.new(newest, &{&1.environment_id, &1})

      named =
        Enum.map(environments, fn environment ->
          environment
          |> Map.put(:carried, Map.get(carried, environment.id))
          |> Map.put(:written, Map.get(written, environment.branch))
          |> named_column(Map.get(by_environment, environment.id), releases, %{
            saved: saved,
            default: default
          })
        end)

      {:ok, named ++ [default]}
    else
      {:error, error} ->
        Logger.error(
          "Failed to read what tenant #{tenant_id}'s environments run: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  The environment `promote/3` would make release `release_id` live in:
  the next one after the furthest it is live in (from the start when it
  is live in none) that takes releases, the default environment
  included; `nil` when it is live in the last one already.
  """
  @spec promote_target([column()], String.t()) :: column() | nil
  def promote_target(columns, release_id) do
    furthest =
      columns
      |> Enum.with_index()
      |> Enum.filter(fn {column, _index} -> live_here?(column, release_id) end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.max(fn -> -1 end)

    columns
    |> Enum.drop(furthest + 1)
    |> Enum.find(&(&1.source in [:releases, :default]))
  end

  @doc """
  The environment after `key` in the order that takes releases, for a
  pipeline promoted from it (`promote_pipeline/4`); nil when none.
  """
  @spec next_after([column()], String.t() | :default) :: column() | nil
  def next_after(columns, key) do
    columns
    |> Enum.drop_while(&(&1.key != key))
    |> Enum.drop(1)
    |> Enum.find(&(&1.source in [:releases, :default]))
  end

  @doc """
  The environments among `columns` that serve release `release_id` as
  their own, in order: not one that only follows the default
  environment's.
  """
  @spec live_in([column()], String.t()) :: [column()]
  def live_in(columns, release_id), do: Enum.filter(columns, &live_here?(&1, release_id))

  defp live_here?(%{release: %{id: id}, follows_default: false}, release_id), do: id == release_id
  defp live_here?(_column, _release_id), do: false

  @doc """
  The named environments each release was ever made live in, release id
  => environment ids: where `roll_back/4` can take it back to.
  `{:ok, map}` or `:error` (logged).
  """
  @spec been_live_in(String.t()) :: {:ok, %{String.t() => MapSet.t(String.t())}} | :error
  def been_live_in(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT DISTINCT release_id::text, environment_id::text " <>
             "FROM pipeline_release_activations WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.reduce(rows, %{}, fn [release_id, environment_id], acc ->
           Map.update(
             acc,
             release_id,
             MapSet.new([environment_id]),
             &MapSet.put(&1, environment_id)
           )
         end)}

      {:error, error} ->
        Logger.error(
          "Failed to read where tenant #{tenant_id}'s releases were live: #{inspect(error)}"
        )

        :error
    end
  end

  @doc """
  Makes release `release_id` live in the next environment
  (`promote_target/2`): a named one through `activate/4`, the default
  one through `Releases.activate/3`, which needs release control.
  `{:ok, column}` names where it went; `{:error, :no_next_environment}`
  when it is live in the last one.
  """
  @spec promote(Alternera.Accounts.Tenant.t(), String.t(), term()) ::
          {:ok, column()} | {:error, term()}
  def promote(tenant, release_id, actor) do
    with {:ok, columns} <- overview_or_error(tenant.id) do
      case promote_target(columns, release_id) do
        nil ->
          Logger.warning(
            "Release #{release_id} of tenant #{tenant.id} not promoted: it is live in the " <>
              "last environment"
          )

          {:error, :no_next_environment}

        target ->
          make_live(tenant, release_id, target, actor)
      end
    end
  end

  @doc """
  Promotes one pipeline from environment `from` (an id, or `:default`):
  a release of just it, at the revision `from` runs, made live in the
  next environment (`next_after/2`). `{:ok, release, column}`;
  `{:error, :not_in_environment}` when `from` does not run it.
  """
  @spec promote_pipeline(
          Alternera.Accounts.Tenant.t(),
          String.t(),
          String.t() | :default,
          term()
        ) ::
          {:ok, PipelineRelease.t(), column()} | {:error, term()}
  def promote_pipeline(tenant, pipeline_id, from, actor) do
    # Asked before the release is made, or a refusal would leave it behind.
    with :ok <- Releases.feature_on(tenant.id),
         {:ok, columns} <- overview_or_error(tenant.id),
         {:ok, source} <- find_column(columns, from),
         {:ok, revision} <- runs(source, pipeline_id),
         {:ok, target} <- next_or_error(columns, from),
         {:ok, release} <-
           Releases.create(tenant.id, actor,
             revisions: %{pipeline_id => revision},
             name: "Promoted from #{source.name}"
           ),
         {:ok, column} <- make_live(tenant, release.id, target, actor) do
      {:ok, release, column}
    else
      {:error, error} ->
        Logger.warning(
          "Pipeline #{pipeline_id} of tenant #{tenant.id} not promoted from " <>
            "#{inspect(from)}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp overview_or_error(tenant_id) do
    case overview(tenant_id) do
      {:ok, columns} -> {:ok, columns}
      :error -> {:error, :unread}
    end
  end

  defp find_column(columns, key) do
    case Enum.find(columns, &(&1.key == key)) do
      nil -> {:error, :environment_not_found}
      column -> {:ok, column}
    end
  end

  defp runs(%{items: items}, pipeline_id) do
    case Map.fetch(items, pipeline_id) do
      {:ok, revision} -> {:ok, revision}
      :error -> {:error, :not_in_environment}
    end
  end

  defp next_or_error(columns, from) do
    case next_after(columns, from) do
      nil -> {:error, :no_next_environment}
      target -> {:ok, target}
    end
  end

  defp make_live(tenant, release_id, %{key: :default} = target, actor) do
    if Releases.control?(tenant.id) do
      with {:ok, _release} <- Releases.activate(tenant, release_id, actor), do: {:ok, target}
    else
      Logger.warning(
        "Release #{release_id} of tenant #{tenant.id} not made live: release control is off"
      )

      {:error, :release_control_off}
    end
  end

  defp make_live(tenant, release_id, target, actor) do
    with {:ok, _activation} <- activate(tenant.id, release_id, target.key, actor),
         do: {:ok, target}
  end

  # The tenant's environments, in its order, with the licence (Pipelines
  # does not depend on Testing, so the rows are read plainly).
  defp named_environments(tenant_id) do
    if Licensing.feature_enabled?(:environments) do
      case SQL.query(
             Repo,
             # A read row of another branch, or of an environment that no
             # longer runs here, is not the environment's now.
             # A local environment's row is an import's, a remote one's a
             # sighting (`seen`): a row of the other kind is not shown.
             "SELECT e.id::text, e.name, e.color, e.source, e.git_branch, e.location, " <>
               "r.state, r.commit, r.release_id::text, r.error, r.replaced, r.release_info, " <>
               "r.read_at FROM environments e " <>
               "LEFT JOIN environment_git_reads r ON r.environment_id = e.id " <>
               "AND r.branch = e.git_branch " <>
               "AND (r.state = 'seen') = (e.location = 'remote') " <>
               "WHERE e.tenant_id = $1 ORDER BY e.position, e.name",
             [Ecto.UUID.dump!(tenant_id)]
           ) do
        {:ok, %{rows: rows}} ->
          {:ok,
           for [id, name, color, source, branch, location | read] <- rows do
             %{
               id: id,
               name: name,
               color: color,
               source: source_atom(source),
               location: if(location == "remote", do: :remote, else: :local),
               branch: branch,
               git_read: git_read(branch, read)
             }
           end}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, []}
    end
  end

  # A row is written for an environment that runs here and has a branch.
  defp git_read(_branch, [nil | _rest]), do: nil
  defp git_read(nil, _read), do: nil

  defp git_read(branch, [state, commit, release_id, error, replaced, info, read_at]) do
    %{
      state: git_read_state(state),
      branch: branch,
      commit: commit,
      release_id: release_id,
      error: error,
      replaced: replaced,
      release_info: info,
      read_at: read_at
    }
  end

  defp named_baselines(_tenant_id, []), do: {:ok, %{}}
  defp named_baselines(tenant_id, _environments), do: branch_baselines(tenant_id)

  defp named_written(_tenant_id, []), do: {:ok, %{}}

  defp named_written(tenant_id, _environments) do
    case SQL.query(
           Repo,
           """
           SELECT DISTINCT ON (branch) branch, release_id::text, commit, activated_at,
             array_agg(commit) OVER (PARTITION BY branch) FROM (
             SELECT git_branch AS branch, release_id, git_commit AS commit, activated_at
             FROM pipeline_release_activations
             WHERE tenant_id = $1 AND git_state = 'written'
             UNION ALL
             SELECT write_back_branch, release_id, write_back_commit, activated_at
             FROM pipeline_release_activations
             WHERE tenant_id = $1 AND write_back_state = 'written') w
           ORDER BY branch, activated_at DESC
           """,
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Map.new(rows, fn [branch, release_id, commit, at, commits] ->
           {branch, %{release_id: release_id, commit: commit, at: at, commits: commits}}
         end)}

      {:error, error} ->
        Logger.error(
          "Failed to read what tenant #{tenant_id} last wrote to its branches: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp release_ids(newest, written, environments) do
    Enum.map(newest, & &1.release_id) ++
      Enum.map(Map.values(written), & &1.release_id) ++
      for(%{git_read: %{release_id: id}} when is_binary(id) <- environments, do: id)
  end

  @doc """
  What the git branch of each environment of tenant `tenant_id` that has
  one last held, pipeline id => revision: per pipeline the highest
  revision of any release imported from the branch
  (`imported_from["git"]`, `EnvironmentGitPoll`) or written to it from
  here, back or as the next environment's (`write_back_state` or
  `git_state` written, `EnvironmentGit`). A release holds only
  its own selection, so a pipeline keeps the revision of the last release
  on the branch that held it. A pipeline
  saved past its revision here was edited on this installation since.
  `{:ok, %{environment_id => baseline}}`, an environment with neither left
  out; `environment_id` narrows it to that one. `{:error, reason}` when
  the rows could not be read.
  """
  @spec branch_baselines(String.t(), String.t() | nil) ::
          {:ok, %{String.t() => %{String.t() => pos_integer()}}} | {:error, term()}
  def branch_baselines(tenant_id, environment_id \\ nil) do
    case SQL.query(
           Repo,
           """
           WITH held AS (
             SELECT e.id AS environment_id, r.selection FROM environments e
             JOIN pipeline_releases r ON r.tenant_id = e.tenant_id
               AND r.imported_from->'git'->>'branch' = e.git_branch
             WHERE e.tenant_id = $1 AND e.git_branch IS NOT NULL
               AND ($2::uuid IS NULL OR e.id = $2::uuid)
             UNION ALL
             SELECT e.id, r.selection FROM environments e
             JOIN pipeline_release_activations a ON a.tenant_id = e.tenant_id
               AND ((a.write_back_state = 'written' AND a.write_back_branch = e.git_branch)
                 OR (a.git_state = 'written' AND a.git_branch = e.git_branch))
             JOIN pipeline_releases r ON r.id = a.release_id
             WHERE e.tenant_id = $1 AND e.git_branch IS NOT NULL
               AND ($2::uuid IS NULL OR e.id = $2::uuid))
           SELECT h.environment_id::text, s.key, max(s.value::integer)
           FROM held h, jsonb_each_text(h.selection) s
           GROUP BY h.environment_id, s.key
           """,
           [Ecto.UUID.dump!(tenant_id), environment_id && Ecto.UUID.dump!(environment_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.reduce(rows, %{}, fn [id, pipeline_id, revision], baselines ->
           Map.update(
             baselines,
             id,
             %{pipeline_id => revision},
             &Map.put(&1, pipeline_id, revision)
           )
         end)}

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id}'s branch baselines: #{inspect(error)}")
        {:error, error}
    end
  end

  defp git_read_state("imported"), do: :imported
  defp git_read_state("skipped"), do: :skipped
  defp git_read_state("held"), do: :held
  defp git_read_state("failed"), do: :failed
  defp git_read_state("seen"), do: :seen

  defp source_atom("saves"), do: :saves
  defp source_atom(_releases), do: :releases

  defp newest_activations(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT DISTINCT ON (environment_id) environment_id::text, release_id::text, " <>
             "items, activated_at, compile_state, compiled_version, compile_error, " <>
             "git_state, git_branch, git_commit, git_error, write_back_state, " <>
             "write_back_branch, write_back_commit, write_back_error " <>
             "FROM pipeline_release_activations WHERE tenant_id = $1 " <>
             "ORDER BY environment_id, activated_at DESC",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         for [environment_id, release_id, items, activated_at, state, version, error | writes] <-
               rows do
           {git, write_back} = Enum.split(writes, 4)

           %{
             environment_id: environment_id,
             release_id: release_id,
             items: items,
             activated_at: activated_at,
             compile: %{state: compile_state(state), version: version, error: error},
             git: git(git),
             write_back: git(write_back)
           }
         end}

      {:error, error} ->
        {:error, error}
    end
  end

  defp compile_state("compiling"), do: :compiling
  defp compile_state("compiled"), do: :compiled
  defp compile_state("failed"), do: :failed
  defp compile_state(nil), do: nil

  defp git([nil | _rest]), do: nil

  defp git([state, branch, commit, error]) do
    state =
      case state do
        "writing" -> :writing
        "written" -> :written
        "failed" -> :failed
      end

    %{state: state, branch: branch, commit: commit, error: error}
  end

  defp releases_by_id(_tenant_id, []), do: {:ok, %{}}

  defp releases_by_id(tenant_id, ids) do
    PipelineRelease
    |> Ash.Query.filter(id in ^Enum.uniq(ids))
    |> Ash.read(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, releases} -> {:ok, Map.new(releases, &{&1.id, &1})}
      {:error, error} -> {:error, error}
    end
  end

  # The default environment: what release control makes live, its release
  # the one activated last; without release control what is saved.
  defp default_column(tenant_id) do
    with {:ok, items} <- default_set(tenant_id),
         {:ok, release} <- default_release(tenant_id) do
      {:ok,
       %{
         key: :default,
         name: @default_name,
         color: nil,
         source: :default,
         release: release,
         activated_at: release && release.activated_at,
         follows_default: false,
         items: items,
         compile: nil,
         git: nil,
         write_back: nil,
         git_read: nil,
         baseline: nil
       }}
    end
  end

  defp default_release(tenant_id) do
    if Releases.control?(tenant_id) do
      PipelineRelease
      |> Ash.Query.filter(not is_nil(activated_at))
      |> Ash.Query.sort(activated_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    else
      {:ok, nil}
    end
  end

  defp saved_set(tenant_id) do
    with {:ok, rows} <- pipeline_rows(tenant_id) do
      {:ok, Map.new(rows, fn [id, revision, _released] -> {id, revision} end)}
    end
  end

  defp named_column(environment, newest, releases, %{saved: saved, default: default}) do
    base = %{
      key: environment.id,
      name: environment.name,
      color: environment.color,
      source: environment.source,
      release: nil,
      activated_at: nil,
      follows_default: false,
      items: %{},
      compile: nil,
      git: nil,
      write_back: nil,
      git_read: environment.git_read,
      location: environment.location,
      branch: environment.branch,
      elsewhere: nil,
      # What a local environment's branch last held: a pipeline saved past
      # it was edited here.
      baseline: if(environment.location == :local, do: environment.carried)
    }

    case {environment.source, newest} do
      {:releases, newest}
      when environment.location == :remote and is_binary(environment.branch) ->
        on_branch(base, environment, newest, releases)

      {:saves, _newest} ->
        %{base | items: saved}

      {:releases, nil} ->
        %{base | release: default.release, follows_default: true, items: default.items}

      {:releases, newest} ->
        %{
          base
          | release: Map.get(releases, newest.release_id),
            activated_at: newest.activated_at,
            items: newest.items,
            compile: newest.compile,
            git: newest.git,
            write_back: newest.write_back
        }
    end
  end

  # A remote environment with a branch shows what was last written to it,
  # not what it runs: the release on it when this installation knows it
  # (wrote it, or took it in) and that release's pipelines, and
  # `elsewhere`, the header of a release made on another installation (a
  # hotfix), until it is taken in; the branch's pipelines are then known
  # only as far as earlier releases on it carried them.
  defp on_branch(base, environment, newest, releases) do
    {release_id, at, elsewhere} = branch_release(environment.written, environment.git_read)
    release = release_id && Map.get(releases, release_id)

    %{
      base
      | release: release,
        activated_at: at,
        items: if(release, do: release.selection, else: environment.carried || %{}),
        elsewhere: elsewhere,
        git: newest && newest.git,
        write_back: newest && newest.write_back
    }
  end

  # The newer of what this installation last wrote to the branch and what
  # the poll last saw on it. A write to a remote environment's branch
  # updates the read row as it lands (`EnvironmentGit`), so a row at any
  # commit this installation wrote stands for its newest write (the newest
  # write's own commit, or an older one the row has not caught up from),
  # and a row at any other commit (taken in, or made elsewhere) came after
  # every write, which would have replaced it.
  defp branch_release(nil, nil), do: {nil, nil, nil}
  defp branch_release(written, nil), do: {written.release_id, written.at, nil}
  defp branch_release(nil, seen), do: seen_release(seen)

  defp branch_release(written, seen) do
    if seen.commit in written.commits,
      do: {written.release_id, written.at, nil},
      else: seen_release(seen)
  end

  defp seen_release(%{release_id: id} = seen) when is_binary(id), do: {id, seen.read_at, nil}
  defp seen_release(seen), do: {nil, seen.read_at, seen.release_info || %{}}

  @doc "What the environment `request` runs in serves (see the moduledoc)."
  @spec served(map() | nil) :: served()
  def served(request) do
    case TenantVars.environment(request) do
      nil ->
        :default

      environment_id ->
        case EnvironmentSettings.source(environment_id) do
          :saves -> {:saves, environment_id}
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
  revision (a pipeline disabled at it, or held there by a migration
  (`run_items/2`), left out): `{:ok, pipelines}`, or
  `:error` (logged) when one cannot be read: a set without it could skip an
  auth pipeline, so the environment's requests are refused instead.
  """
  @spec pipelines(String.t(), active()) :: {:ok, [map()]} | :error
  def pipelines(tenant_id, active) do
    with {:ok, items} <- run_items(tenant_id, active), do: read_back(tenant_id, items)
  end

  @doc """
  What `active` runs, pipeline id => revision: its set without the pipelines a
  migration holds in its environment (`MigrationUnit.held/3`), or `:error`
  (logged). The set itself keeps them, for the next release over it.
  """
  @spec run_items(String.t(), active()) :: {:ok, %{String.t() => pos_integer()}} | :error
  def run_items(tenant_id, %{items: items, activation: activation}) do
    with {:ok, holds} <- MigrationUnit.holds(tenant_id) do
      held = MigrationUnit.held(holds, to_string(activation.environment_id))
      {:ok, Map.reject(items, fn {id, _revision} -> to_string(id) in held end)}
    end
  end

  defp read_back(tenant_id, items) do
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
  :not_releases}` for an environment that follows saves, with
  `{:error, :not_licensed}` without the `environments` licence, and with
  `{:error, {:missing_variables, items}}` while a variable its pipelines
  reference is missing (`Releases.variable_check/1`), unless the
  environment is remote: its variables are on its own installation, which
  checks them when it makes the release live, and with a guard's reason
  (`ActivationGuards`), such as `{:waits_for_yes, waits}`, or with
  `{:goes_live, text}` while what goes live with it may not (`GoesLive`).
  `{:ok, activation}`.
  """
  @spec activate(String.t(), String.t(), String.t(), term()) ::
          {:ok, PipelineReleaseActivation.t()} | {:error, term()}
  def activate(tenant_id, release_id, environment_id, actor) do
    with :ok <- Releases.feature_on(tenant_id),
         {:ok, location} <- takes_releases(tenant_id, environment_id),
         {:ok, release} <- Releases.get(tenant_id, release_id, actor),
         :ok <- variables_ready(release, location),
         :ok <-
           ActivationGuards.check(
             tenant_id,
             Map.keys(release.selection || %{})
           ),
         :ok <- GoesLive.check(tenant_id, release.selection || %{}, environment_id, actor) do
      settle = fn before ->
        GoesLive.settle(
          tenant_id,
          %{
            environment_id: environment_id,
            selection: release.selection || %{},
            before: before
          },
          actor
        )
      end

      record(tenant_id, environment_id, actor, release, settle, fn base ->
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
  never was, `{:error, :not_licensed}` without the `environments` licence.
  """
  @spec roll_back(String.t(), String.t(), String.t(), term()) ::
          {:ok, PipelineReleaseActivation.t()} | {:error, term()}
  def roll_back(tenant_id, release_id, environment_id, actor) do
    with {:ok, _location} <- takes_releases(tenant_id, environment_id),
         {:ok, release} <- Releases.get(tenant_id, release_id, actor) do
      record(tenant_id, environment_id, actor, release, fn _before -> :ok end, fn _base ->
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

  # Named environments are licensed: without the licence no release is
  # made live in one (a request would not be served from it either,
  # `Proxy.RequestEnvironment`).
  defp takes_releases(tenant_id, environment_id) do
    if Licensing.feature_enabled?(:environments) do
      environment_source(tenant_id, environment_id)
    else
      Logger.warning(
        "No release made live in environment #{environment_id} of tenant #{tenant_id}: " <>
          "the environments licence is off"
      )

      {:error, :not_licensed}
    end
  end

  defp environment_source(tenant_id, environment_id) do
    case SQL.query(
           Repo,
           "SELECT source, location FROM environments WHERE id = $1 AND tenant_id = $2",
           [Ecto.UUID.dump!(environment_id), Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: [["releases", "remote"]]}} ->
        {:ok, :remote}

      {:ok, %{rows: [["releases", _local]]}} ->
        {:ok, :local}

      {:ok, %{rows: [[_saves, _location]]}} ->
        {:error, :not_releases}

      {:ok, %{rows: []}} ->
        {:error, :environment_not_found}

      {:error, error} ->
        Logger.error("Failed to read environment #{environment_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp variables_ready(_release, :remote), do: :ok

  defp variables_ready(release, :local) do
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
  # `settle` runs once the environment serves the set, given what it served
  # before (`GoesLive`).
  defp record(tenant_id, environment_id, actor, release, settle, set) do
    Repo.transaction(fn ->
      with :ok <- ApplyRelease.lock(tenant_id),
           :ok <- TenantFeatures.hold_releases_on(tenant_id),
           {:ok, base} <- serving(tenant_id, environment_id),
           {:ok, items, versions, cutoff} <- set.(base),
           :ok <- Revisions.pin(tenant_id, items),
           {:ok, activation} <-
             insert(tenant_id, environment_id, actor, release, {items, versions, cutoff}),
           :ok <- settle.(base) do
        activation
      else
        {:error, :releases_off} -> Repo.rollback(Releases.feature_off_error())
        {:error, error} -> Repo.rollback(error)
        :error -> Repo.rollback(:unread)
      end
    end)
    |> case do
      {:ok, activation} ->
        # Every node's lists of the tenant, so the environment's next
        # request reads its new set (`Engine`, `Pipelines.Cache.clear/2`).
        ClearCacheAfterChange.announce(tenant_id)
        # Interpreted until its set is compiled (`EnvironmentCompiles`).
        EnvironmentCompiles.after_activation(tenant_id, environment_id)
        # To the next environment's git branch, when it has one (`EnvironmentGit`).
        EnvironmentGit.after_activation(tenant_id, environment_id, activation.id)
        GoesLive.committed(tenant_id)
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
