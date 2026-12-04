defmodule Alternera.Pipelines.EnvironmentGit do
  @moduledoc """
  Writes a release made live in a named environment to the git branch of
  the environment after it (docs/ENVIRONMENTS_DESIGN.md, step 5c), so the
  machine that runs that environment can import it.

  Every activation (`EnvironmentReleases.activate/4`, `roll_back/4`)
  calls `after_activation/3`. The environment after it is the next in the
  tenant's order that takes releases (`EnvironmentReleases.next_after/2`;
  one that follows saves is passed over). When that one has a
  `git_branch`, the tenant has a git connection (`GitConnection`) and the
  `environments` licence, the activation is marked `:writing` with the
  branch and a job of this worker (queue `git`) is enqueued. Nothing is
  written otherwise.

  The job writes the release the activation made live as a directory
  (`ExportImport.ReleaseDirectory`, through `Hooks.git_release_files/4`):
  its frozen tests masked by the tenant's masking rules, or left out when
  the connection says so (`frozen_tests`); `source` names the environment
  it went live in and who made it live, by display name, never an email
  address. `Git.write_branch/4` commits it to the branch, replacing only
  the release's own paths, and pushes. A release that changes nothing on
  the branch makes no commit.

  The job works out the environment after this one again when it runs, so
  an order changed meanwhile is followed, and writes nothing once the
  licence is off. Writes from one environment run one at a time on every
  node (`:global.trans/2`), and only an environment's newest activation is
  written: an older one whose job runs late is cleared (its `git_state`
  back to nil), since the newer one's job writes what the environment
  serves. The outcome is recorded on the activation in SQL (`git_state`,
  `git_branch`, `git_commit`, `git_error`) and told to the tenant's open
  pages (`{:pipelines_released, tenant_id}` on `pipelines:<tenant>`); the
  pipeline caches stay, as nothing served changed. A failure is logged,
  recorded and raised as a notice, which the environment's next good write
  resolves, or its next activation with nothing to write. A failure that
  may pass is tried again by Oban (five attempts in all); one that would
  fail the same way (no right to push, a protected branch, the activation
  gone) is not. A write still marked
  `:writing` half an hour after its activation lost its job, and
  `recover/1`, which the hourly cleanup runs, enqueues it again.

  A host key the run took, when the connection stored none, is stored as
  `Test connection` stores it (`GitConnections.record_known_hosts/2`).
  """

  # One waiting job per activation: `recover/1` re-enqueues a write whose
  # job was lost, and must not queue a second beside one still waiting. A
  # job left `executing` by a node that stopped is not counted.
  use Oban.Worker,
    queue: :git,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:activation_id],
      states: [:available, :scheduled, :retryable]
    ]

  require Logger

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.GitConnection
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.PipelineReleaseActivation
  alias Alternera.Repo
  alias Alternera.SystemActor
  alias Ecto.Adapters.SQL

  require Ash.Query

  @doc """
  Marks activation `activation_id` of environment `environment_id`
  `:writing` and enqueues its write, when the environment after it has a
  branch to write to (see the moduledoc). Always `:ok`: the activation
  stands whatever the write does.
  """
  @spec after_activation(String.t(), String.t(), String.t()) :: :ok
  def after_activation(tenant_id, environment_id, activation_id) do
    with true <- Licensing.feature_enabled?(:environments),
         {:ok, %{git_branch: branch}} when is_binary(branch) <-
           target(tenant_id, environment_id),
         {:ok, true} <- connected?(tenant_id) do
      record(activation_id, :writing, branch, nil, nil)

      tenant_id
      |> enqueue(environment_id, activation_id)
      |> case do
        {:ok, _job} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Release activation #{activation_id} of tenant #{tenant_id} not written to git " <>
              "branch #{branch}: its job did not start: #{inspect(error)}"
          )

          record(activation_id, :failed, branch, nil, "The write could not be started.")
          :ok
      end
    else
      # Nothing to write from this environment now: an earlier failure's
      # notice is old news.
      {:ok, _no_branch_or_connection} ->
        resolve_notice(tenant_id, environment_id)

      false ->
        resolve_notice(tenant_id, environment_id)

      {:error, _logged} ->
        :ok
    end
  end

  @doc """
  The environment after `environment_id` in the tenant's order that takes
  releases, with its id and `git_branch`: `{:ok, target}`, `{:ok, nil}`
  when the default environment (or none) comes next, or `{:error,
  reason}` (logged).
  """
  @spec target(String.t(), String.t()) ::
          {:ok, %{id: String.t(), name: String.t(), git_branch: String.t() | nil} | nil}
          | {:error, term()}
  def target(tenant_id, environment_id) do
    case SQL.query(
           Repo,
           "SELECT id::text, name, source, git_branch FROM environments WHERE tenant_id = $1 " <>
             "ORDER BY position, name",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         rows
         |> Enum.drop_while(fn [id | _rest] -> id != environment_id end)
         |> Enum.drop(1)
         |> Enum.find_value(fn
           [id, name, "releases", branch] -> %{id: id, name: name, git_branch: branch}
           _saves -> nil
         end)}

      {:error, error} ->
        Logger.error(
          "Failed to read the environment after #{environment_id} of tenant #{tenant_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp enqueue(tenant_id, environment_id, activation_id) do
    %{tenant_id: tenant_id, environment_id: environment_id, activation_id: activation_id}
    |> new()
    |> Oban.insert()
  end

  # A write still marked `:writing` this long after its activation lost its
  # job: five attempts with Oban's backoff end within minutes.
  @lost_after_minutes 30

  @doc """
  Enqueues again the write of each environment of tenant `tenant_id`
  whose newest activation is still marked `:writing` #{@lost_after_minutes}
  minutes after it was made: its job was lost (the node stopped while it
  ran or before it was taken). `{:ok, count}` enqueued, or `{:error,
  reason}` (logged). The hourly cleanup of each tenant runs it
  (`Workers.DataCleanupWorker`).
  """
  @spec recover(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def recover(tenant_id) do
    case SQL.query(
           Repo,
           """
           SELECT a.environment_id::text, a.id::text FROM (
             SELECT DISTINCT ON (environment_id) id, environment_id, git_state, activated_at
             FROM pipeline_release_activations WHERE tenant_id = $1
             ORDER BY environment_id, activated_at DESC) a
           WHERE a.git_state = 'writing'
             AND a.activated_at < now() - make_interval(mins => $2)
           """,
           [Ecto.UUID.dump!(tenant_id), @lost_after_minutes]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.count(rows, &requeued?(tenant_id, &1))}

      {:error, error} ->
        Logger.error(
          "Failed to read tenant #{tenant_id}'s git writes left undone: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp requeued?(tenant_id, [environment_id, activation_id]) do
    case enqueue(tenant_id, environment_id, activation_id) do
      {:ok, %Oban.Job{conflict?: true}} ->
        false

      {:ok, _job} ->
        Logger.warning(
          "Activation #{activation_id} of tenant #{tenant_id} was left writing to git; " <>
            "its write is enqueued again"
        )

        true

      {:error, error} ->
        Logger.error(
          "Could not enqueue again the git write of activation #{activation_id}: " <>
            inspect(error)
        )

        false
    end
  end

  defp connected?(tenant_id) do
    case SQL.query(Repo, "SELECT 1 FROM git_connections WHERE tenant_id = $1", [
           Ecto.UUID.dump!(tenant_id)
         ]) do
      {:ok, %{rows: rows}} ->
        {:ok, rows != []}

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id}'s git connection: #{inspect(error)}")
        {:error, error}
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{
          "tenant_id" => tenant_id,
          "environment_id" => environment_id,
          "activation_id" => activation_id
        }
      }) do
    write(tenant_id, environment_id, activation_id)
  end

  @doc """
  Writes activation `activation_id` of environment `environment_id` to
  the branch of the environment after it, as the order stands now (the
  job's work, see the moduledoc): `:ok` when written or nothing is to be
  written, `{:error, message}` when it failed and may pass on a later try,
  `{:cancel, message}` when a try would fail the same way. Nothing is
  written once the `environments` licence is off.
  """
  @spec write(String.t(), String.t(), String.t()) ::
          :ok | {:error, String.t()} | {:cancel, String.t()}
  def write(tenant_id, environment_id, activation_id) do
    if Licensing.feature_enabled?(:environments) do
      :global.trans({{__MODULE__, tenant_id, environment_id}, self()}, fn ->
        write_locked(tenant_id, environment_id, activation_id)
      end)
    else
      Logger.info(
        "Activation #{activation_id} of tenant #{tenant_id} not written to git: the " <>
          "environments licence is off"
      )

      record(activation_id, nil, nil, nil, nil)
      resolve_notice(tenant_id, environment_id)
    end
  end

  defp write_locked(tenant_id, environment_id, activation_id) do
    case newest(tenant_id, environment_id) do
      {:ok, ^activation_id} ->
        write_newest(tenant_id, environment_id, activation_id)

      {:ok, _newer} ->
        record(activation_id, nil, nil, nil, nil)
        :ok

      {:error, _error} ->
        failed(
          tenant_id,
          environment_id,
          activation_id,
          nil,
          "The activation could not be read."
        )
    end
  end

  defp write_newest(tenant_id, environment_id, activation_id) do
    case target(tenant_id, environment_id) do
      {:ok, %{git_branch: branch}} when is_binary(branch) ->
        write_branch(tenant_id, environment_id, activation_id, branch)

      {:ok, _none} ->
        Logger.info(
          "Activation #{activation_id} of tenant #{tenant_id} not written to git: the " <>
            "environment after it has no branch any more"
        )

        record(activation_id, nil, nil, nil, nil)
        resolve_notice(tenant_id, environment_id)

      {:error, _error} ->
        failed(
          tenant_id,
          environment_id,
          activation_id,
          nil,
          "The environment could not be read."
        )
    end
  end

  defp write_branch(tenant_id, environment_id, activation_id, branch) do
    record(activation_id, :writing, branch, nil, nil)

    with {:ok, connection} <- connection(tenant_id),
         {:ok, activation} <- activation(tenant_id, activation_id),
         {:ok, files} <- files(tenant_id, environment_id, activation, connection),
         {:ok, written} <-
           Git.write_branch(connection, branch, files, commit(environment_id, activation)),
         :ok <- GitConnections.record_known_hosts(connection, written.known_hosts) do
      Logger.info(
        "Release #{activation.release.version} of tenant #{tenant_id} written to git branch " <>
          "#{branch} at #{written.commit}#{if written.changed, do: "", else: " (unchanged)"}"
      )

      record(activation_id, :written, branch, written.commit, nil)
      tell_pages(tenant_id)
      resolve_notice(tenant_id, environment_id)
    else
      {:error, message} ->
        failed(tenant_id, environment_id, activation_id, branch, message)

      # Another try would meet the same answer: Oban stops here.
      {:refused, message} ->
        {:error, message} = failed(tenant_id, environment_id, activation_id, branch, message)
        {:cancel, message}
    end
  end

  defp newest(tenant_id, environment_id) do
    case SQL.query(
           Repo,
           "SELECT id::text FROM pipeline_release_activations WHERE tenant_id = $1 AND " <>
             "environment_id = $2 ORDER BY activated_at DESC LIMIT 1",
           [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(environment_id)]
         ) do
      {:ok, %{rows: [[id]]}} ->
        {:ok, id}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Failed to read the newest activation of environment #{environment_id}: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  defp connection(tenant_id) do
    case GitConnections.get(tenant_id, actor: SystemActor.new()) do
      {:ok, %GitConnection{} = connection} -> {:ok, connection}
      {:ok, nil} -> {:refused, "No git connection is set up."}
      {:error, _logged} -> {:error, "The git connection could not be read."}
    end
  end

  defp activation(tenant_id, activation_id) do
    PipelineReleaseActivation
    |> Ash.Query.filter(id == ^activation_id)
    |> Ash.Query.load([:release, :activated_by])
    |> Ash.read_one(actor: SystemActor.new(), tenant: tenant_id)
    |> case do
      {:ok, %PipelineReleaseActivation{} = activation} ->
        {:ok, activation}

      {:ok, nil} ->
        {:refused, "The activation is gone."}

      {:error, error} ->
        Logger.error("Failed to read release activation #{activation_id}: #{inspect(error)}")
        {:error, "The activation could not be read."}
    end
  end

  defp files(tenant_id, environment_id, activation, connection) do
    source =
      %{
        "environment" => environment_name(environment_id),
        "promoted_by" => promoted_by(activation)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    # Masked by the tenant's own rules (`MaskingAccess.scope/2`'s masked
    # scope): the branch is read on other machines.
    case Hooks.git_release_files(activation.release, tenant_id, source, connection.frozen_tests) do
      {:ok, files} ->
        {:ok, files}

      {:error, error} ->
        Logger.error(
          "Release #{activation.release_id} of tenant #{tenant_id} could not be exported for " <>
            "git: #{inspect(error)}"
        )

        {:error, "The release could not be exported."}
    end
  end

  defp environment_name(environment_id) do
    case SQL.query(Repo, "SELECT name FROM environments WHERE id = $1", [
           Ecto.UUID.dump!(environment_id)
         ]) do
      {:ok, %{rows: [[name]]}} ->
        name

      {:ok, %{rows: []}} ->
        nil

      {:error, error} ->
        Logger.error("Failed to read environment #{environment_id}'s name: #{inspect(error)}")
        nil
    end
  end

  # A display name only, never the address: the branch is read elsewhere.
  defp promoted_by(%{activated_by: %{name: name}}) when is_binary(name) do
    if String.trim(name) == "", do: nil, else: String.trim(name)
  end

  defp promoted_by(_activation), do: nil

  defp commit(environment_id, activation) do
    release = activation.release
    from = environment_name(environment_id)
    by = promoted_by(activation)

    # The version and the name, as each is given; a release with neither is
    # named by its number, which this installation alone counts.
    named = Enum.reject([release.version, release.name], &(&1 in [nil, ""]))
    named = if named == [], do: ["##{release.number}"], else: named

    title =
      Enum.join(["Release" | named] ++ if(from, do: ["from", from], else: []), " ")

    # `release.yaml`'s `source` names the installation.
    body = "Made live in #{from || "an environment"}" <> if(by, do: " by #{by}.", else: ".")

    %{message: title <> "\n\n" <> body, author: by || "Alternera"}
  end

  # Writes the git columns of activation `activation_id` (by id: each
  # activation keeps what happened to its own write).
  defp record(activation_id, state, branch, commit, error) do
    case SQL.query(
           Repo,
           # A failure that knows no branch (the activation or the order
           # could not be read) keeps the one recorded when it was enqueued.
           "UPDATE pipeline_release_activations SET git_state = $2, git_branch = " <>
             "CASE WHEN $2 = 'failed' THEN coalesce($3, git_branch) ELSE $3 END, " <>
             "git_commit = $4, git_error = $5 WHERE id = $1",
           [Ecto.UUID.dump!(activation_id), state && Atom.to_string(state), branch, commit, error]
         ) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to record the git write of activation #{activation_id}: #{inspect(error)}"
        )

        :ok
    end
  end

  defp failed(tenant_id, environment_id, activation_id, branch, message) do
    Logger.error(
      "Activation #{activation_id} of tenant #{tenant_id} not written to git branch " <>
        "#{branch || "?"}: #{message}"
    )

    record(activation_id, :failed, branch, nil, message)
    tell_pages(tenant_id)

    SystemNotifications.upsert(
      notice_reference(environment_id),
      :warning,
      "Release not written to git",
      "A release made live in an environment was not written to the next one's git branch: " <>
        message,
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=releases",
      link_text: "View releases"
    )

    {:error, message}
  end

  defp resolve_notice(tenant_id, environment_id) do
    SystemNotifications.resolve(notice_reference(environment_id), tenant_id: tenant_id)
    :ok
  end

  # The Releases tab shows the write. A page message only, not
  # `ClearCacheAfterChange.announce/1`: nothing the tenant serves changed,
  # so its pipeline caches stay.
  defp tell_pages(tenant_id) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           "pipelines:#{tenant_id}",
           {:pipelines_released, tenant_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to tell tenant #{tenant_id}'s pages of a git write: #{inspect(error)}"
        )
    end
  end

  @doc "The reference of the notice a failed write from `environment_id` raises."
  @spec notice_reference(String.t()) :: String.t()
  def notice_reference(environment_id), do: "environment_git_failed:#{environment_id}"
end
