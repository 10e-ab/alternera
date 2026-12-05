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
  address. `Git.write_branch/5` commits it to the branch, replacing only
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

  ## Writing back (step 5e)

  An environment that runs here and has a branch of its own (Prod, on the
  machine that reads `release/prod`) gets its releases from that branch.
  A release made live in it that did not come from the branch (a hotfix
  made here: not imported from it, `imported_from["git"]`, nor written to
  it by this installation) is written back to it too, so the machine
  before sees what runs here and can take it in. That write is the
  activation's second, with columns of its own (`write_back_state`,
  `write_back_branch`, `write_back_commit`, `write_back_error`), a job of
  its own (the activation in `back_activation_id`), lock and notice
  (`environment_git_back_failed:<environment>`), and the same rules as the
  first. It writes only over a commit this installation has dealt with:
  the one the environment's poll settled (`EnvironmentGitRead`, imported,
  skipped or failed) or its own newest write back. A branch at any other
  commit holds a release not read here yet, which the write would lose,
  so the write fails and Oban tries it again once the poll has read it.

  ## Sending to a remote environment (step 5e C)

  A remote environment with a branch (Prod, seen from the test machine)
  runs on another installation; making a release live in it here records
  the activation and writes the release to its branch through the same
  second write, for Prod's installation to take in. Its `source` leaves
  out the environment, which it has not gone live in, and the commit
  reads "Release … for Prod" / "Sent to Prod by …". It writes over the
  commits the poll saw on that branch (`EnvironmentGitRead` `seen`) and
  the newest written there from here, to it or as the next write.

  Neither write lands over a release on the branch made on another
  installation that the poll saw and nobody took in (a `seen` row with no
  release, of a remote environment whose branch it is):
  `Git.write_branch/5`'s `never_on:` refuses it, as it would be lost to
  this installation. Taking it in (`EnvironmentGitPoll.take_in/4`) lifts
  the refusal and starts the refused writes again (`resend_failed/2`). A
  write that changes a remote environment's branch records its commit as
  that environment's `seen` row, so its column shows the write at once.
  """

  # One waiting job per activation and write: `recover/1` re-enqueues a
  # write whose job was lost, and must not queue a second beside one still
  # waiting. A job left `executing` by a node that stopped is not counted.
  # The write back names its activation `back_activation_id`, so the two
  # writes of one activation are told apart by their keys alone, and the
  # write to the next branch keeps the args it always had.
  use Oban.Worker,
    queue: :git,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:activation_id, :back_activation_id],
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
  branch to write to, and its write back when the environment's own
  branch should get it (see the moduledoc). Always `:ok`: the activation
  stands whatever the writes do.
  """
  @spec after_activation(String.t(), String.t(), String.t()) :: :ok
  def after_activation(tenant_id, environment_id, activation_id) do
    start(:next, tenant_id, environment_id, activation_id)
    start(:back, tenant_id, environment_id, activation_id)
  end

  defp start(which, tenant_id, environment_id, activation_id) do
    with true <- Licensing.feature_enabled?(:environments),
         {:ok, branch} when is_binary(branch) <-
           branch(which, tenant_id, environment_id, activation_id),
         {:ok, true} <- connected?(tenant_id) do
      record(which, activation_id, :writing, branch, nil, nil)

      case enqueue(tenant_id, environment_id, activation_id, which) do
        {:ok, _job} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Release activation #{activation_id} of tenant #{tenant_id} not written to git " <>
              "branch #{branch}: its job did not start: #{inspect(error)}"
          )

          record(which, activation_id, :failed, branch, nil, "The write could not be started.")
          :ok
      end
    else
      # Nothing to write from this environment now: an earlier failure's
      # notice is old news.
      {:ok, _no_branch_or_connection} ->
        resolve_notice(which, tenant_id, environment_id)

      false ->
        resolve_notice(which, tenant_id, environment_id)

      {:error, _logged} ->
        :ok
    end
  end

  # The branch the write goes to, as things stand: the next environment's,
  # or the environment's own for a release that did not come from it.
  defp branch(:next, tenant_id, environment_id, _activation_id) do
    with {:ok, target} <- target(tenant_id, environment_id),
         do: {:ok, target && target.git_branch}
  end

  defp branch(:back, tenant_id, environment_id, activation_id),
    do: back_branch(tenant_id, environment_id, activation_id)

  @doc """
  The environment's own branch, when activation `activation_id` of
  environment `environment_id` is to be written to it: the environment
  has a branch, and the release came neither from it
  (`imported_from["git"]`) nor went to it from here (an activation's
  written `git_branch`). For an environment that runs here that is a
  hotfix going back; for a remote one, a release sent to it. `{:ok, branch}`, `{:ok, nil}`, or
  `{:error, reason}` (logged).
  """
  @spec back_branch(String.t(), String.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, term()}
  def back_branch(tenant_id, environment_id, activation_id) do
    case SQL.query(
           Repo,
           """
           SELECT e.git_branch FROM environments e
           JOIN pipeline_release_activations a ON a.environment_id = e.id AND a.id = $3
           JOIN pipeline_releases r ON r.id = a.release_id
           WHERE e.tenant_id = $1 AND e.id = $2
             AND e.source = 'releases' AND e.git_branch IS NOT NULL
             AND (r.imported_from->'git'->>'branch') IS DISTINCT FROM e.git_branch
             AND NOT EXISTS (SELECT 1 FROM pipeline_release_activations w
               WHERE w.release_id = r.id AND w.git_state = 'written'
                 AND w.git_branch = e.git_branch)
           """,
           [
             Ecto.UUID.dump!(tenant_id),
             Ecto.UUID.dump!(environment_id),
             Ecto.UUID.dump!(activation_id)
           ]
         ) do
      {:ok, %{rows: [[branch]]}} ->
        {:ok, branch}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Failed to read whether activation #{activation_id} goes back to its own branch: " <>
            inspect(error)
        )

        {:error, error}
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

  defp enqueue(tenant_id, environment_id, activation_id, which) do
    key = if which == :back, do: :back_activation_id, else: :activation_id

    %{tenant_id: tenant_id, environment_id: environment_id}
    |> Map.put(key, activation_id)
    |> new()
    |> Oban.insert()
  end

  @doc """
  Writes again what was refused because `branch` held a release made on
  another installation, once it has been taken in
  (`EnvironmentGitPoll.take_in/4`): of each environment of tenant
  `tenant_id` whose newest activation failed to write to `branch`, to the
  next environment's or its own, that write. Always `:ok`; each start is
  logged as `after_activation/3`'s.
  """
  @spec resend_failed(String.t(), String.t()) :: :ok
  def resend_failed(tenant_id, branch) do
    case SQL.query(
           Repo,
           """
           SELECT a.environment_id::text, a.id::text,
             a.git_state = 'failed' AND a.git_branch = $2,
             a.write_back_state = 'failed' AND a.write_back_branch = $2 FROM (
             SELECT DISTINCT ON (environment_id) id, environment_id, git_state, git_branch,
               write_back_state, write_back_branch
             FROM pipeline_release_activations WHERE tenant_id = $1
             ORDER BY environment_id, activated_at DESC) a
           WHERE (a.git_state = 'failed' AND a.git_branch = $2)
              OR (a.write_back_state = 'failed' AND a.write_back_branch = $2)
           """,
           [Ecto.UUID.dump!(tenant_id), branch]
         ) do
      {:ok, %{rows: rows}} ->
        for [environment_id, activation_id, next?, back?] <- rows,
            {which, true} <- [next: next?, back: back?] do
          Logger.info(
            "Writing activation #{activation_id} of tenant #{tenant_id} to #{branch} again, " <>
              "now that the release it was refused over is taken in"
          )

          start(which, tenant_id, environment_id, activation_id)
        end

        :ok

      {:error, error} ->
        Logger.error(
          "Failed to read tenant #{tenant_id}'s refused writes to #{branch}: #{inspect(error)}"
        )

        :ok
    end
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
           SELECT a.environment_id::text, a.id::text, a.git_state = 'writing',
             a.write_back_state = 'writing' FROM (
             SELECT DISTINCT ON (environment_id) id, environment_id, git_state,
               write_back_state, activated_at
             FROM pipeline_release_activations WHERE tenant_id = $1
             ORDER BY environment_id, activated_at DESC) a
           WHERE (a.git_state = 'writing' OR a.write_back_state = 'writing')
             AND a.activated_at < now() - make_interval(mins => $2)
           """,
           [Ecto.UUID.dump!(tenant_id), @lost_after_minutes]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Enum.sum(
           for [environment_id, activation_id, next?, back?] <- rows,
               {which, true} <- [next: next?, back: back?],
               do:
                 if(requeued?(tenant_id, [environment_id, activation_id], which), do: 1, else: 0)
         )}

      {:error, error} ->
        Logger.error(
          "Failed to read tenant #{tenant_id}'s git writes left undone: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  defp requeued?(tenant_id, [environment_id, activation_id], which) do
    case enqueue(tenant_id, environment_id, activation_id, which) do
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

  @doc """
  Whether tenant `tenant_id`'s activations are written to git at all: the
  `environments` licence and a git connection. A failed read (logged)
  answers false.
  """
  @spec writes?(String.t()) :: boolean()
  def writes?(tenant_id) do
    Licensing.feature_enabled?(:environments) and connected?(tenant_id) == {:ok, true}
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
          "back_activation_id" => activation_id
        }
      }),
      do: write_back(tenant_id, environment_id, activation_id)

  def perform(%Oban.Job{
        args: %{
          "tenant_id" => tenant_id,
          "environment_id" => environment_id,
          "activation_id" => activation_id
        }
      }),
      do: write(tenant_id, environment_id, activation_id)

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
  def write(tenant_id, environment_id, activation_id),
    do: run(:next, tenant_id, environment_id, activation_id)

  @doc """
  Writes activation `activation_id` of environment `environment_id` back
  to the environment's own branch, when it still goes there (the write
  back's job, see the moduledoc). Answers as `write/3`.
  """
  @spec write_back(String.t(), String.t(), String.t()) ::
          :ok | {:error, String.t()} | {:cancel, String.t()}
  def write_back(tenant_id, environment_id, activation_id),
    do: run(:back, tenant_id, environment_id, activation_id)

  defp run(which, tenant_id, environment_id, activation_id) do
    if Licensing.feature_enabled?(:environments) do
      :global.trans({{__MODULE__, which, tenant_id, environment_id}, self()}, fn ->
        write_locked(which, tenant_id, environment_id, activation_id)
      end)
    else
      Logger.info(
        "Activation #{activation_id} of tenant #{tenant_id} not written to git: the " <>
          "environments licence is off"
      )

      record(which, activation_id, nil, nil, nil, nil)
      resolve_notice(which, tenant_id, environment_id)
    end
  end

  defp write_locked(which, tenant_id, environment_id, activation_id) do
    case newest(tenant_id, environment_id) do
      {:ok, ^activation_id} ->
        write_newest(which, tenant_id, environment_id, activation_id)

      {:ok, _newer} ->
        record(which, activation_id, nil, nil, nil, nil)
        :ok

      {:error, _error} ->
        failed(
          which,
          [tenant_id, environment_id, activation_id],
          nil,
          "The activation could not be read."
        )
    end
  end

  defp write_newest(which, tenant_id, environment_id, activation_id) do
    case branch(which, tenant_id, environment_id, activation_id) do
      {:ok, branch} when is_binary(branch) ->
        write_branch(which, [tenant_id, environment_id, activation_id], branch)

      {:ok, nil} ->
        Logger.info(
          "Activation #{activation_id} of tenant #{tenant_id} not written to git: it has no " <>
            "branch to go to any more"
        )

        record(which, activation_id, nil, nil, nil, nil)
        resolve_notice(which, tenant_id, environment_id)

      {:error, _error} ->
        failed(
          which,
          [tenant_id, environment_id, activation_id],
          nil,
          "The environment could not be read."
        )
    end
  end

  defp write_branch(which, [tenant_id, environment_id, activation_id] = ids, branch) do
    record(which, activation_id, :writing, branch, nil, nil)

    with {:ok, connection} <- connection(tenant_id),
         {:ok, activation} <- activation(tenant_id, activation_id),
         {:ok, opts} <- write_opts(which, tenant_id, environment_id, branch),
         sent? = which == :back and remote?(environment_id),
         {:ok, files} <- files(tenant_id, environment_id, activation, connection, sent?),
         {:ok, written} <-
           Git.write_branch(
             connection,
             branch,
             files,
             commit(environment_id, activation, sent?),
             opts
           ),
         :ok <- GitConnections.record_known_hosts(connection, written.known_hosts) do
      Logger.info(
        "Release #{activation.release.version} of tenant #{tenant_id} written " <>
          "#{if which == :back, do: "back ", else: ""}to git branch #{branch} at " <>
          "#{written.commit}#{if written.changed, do: "", else: " (unchanged)"}"
      )

      record(which, activation_id, :written, branch, written.commit, nil)
      if written.changed, do: seen_written(tenant_id, branch, written.commit, activation)
      tell_pages(tenant_id)
      resolve_notice(which, tenant_id, environment_id)
    else
      {:error, message} ->
        failed(which, ids, branch, message)

      # Another try would meet the same answer: Oban stops here.
      {:refused, message} ->
        {:error, message} = failed(which, ids, branch, message)
        {:cancel, message}
    end
  end

  # No write lands over a release on the branch made on another
  # installation that was seen and not taken in (`EnvironmentGitPoll`): it
  # would be lost to this one. A write to the environment's own branch goes
  # only over a commit dealt with here: the one its poll settled or saw,
  # its own newest write there, or the newest write to it from here (see
  # the moduledoc); nil, an empty row, lets it start the branch.
  defp write_opts(which, tenant_id, environment_id, branch) do
    with {:ok, never_on} <- elsewhere_commits(tenant_id, branch) do
      case which do
        :next ->
          {:ok, never_on: never_on}

        :back ->
          with {:ok, only_on} <- known_commits(tenant_id, environment_id, branch),
               do: {:ok, never_on: never_on, only_on: only_on}
      end
    end
  end

  defp elsewhere_commits(tenant_id, branch) do
    case SQL.query(
           Repo,
           # A row of an environment that is no longer remote, or has
           # another branch now, is left from before: the poll rewrites it.
           "SELECT r.commit FROM environment_git_reads r " <>
             "JOIN environments e ON e.id = r.environment_id AND e.location = 'remote' " <>
             "AND e.git_branch = r.branch " <>
             "WHERE r.tenant_id = $1 AND r.branch = $2 AND r.state = 'seen' " <>
             "AND r.release_id IS NULL",
           [Ecto.UUID.dump!(tenant_id), branch]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, List.flatten(rows)}

      {:error, error} ->
        Logger.error(
          "Failed to read what tenant #{tenant_id}'s branch #{branch} holds: #{inspect(error)}"
        )

        {:error, "The branch's last known commit could not be read."}
    end
  end

  defp known_commits(tenant_id, environment_id, branch) do
    case SQL.query(
           Repo,
           """
           SELECT r.commit FROM environment_git_reads r
           WHERE r.environment_id = $1 AND r.branch = $2
             AND r.state IN ('imported', 'skipped', 'failed', 'seen')
           UNION ALL
           (SELECT a.write_back_commit FROM pipeline_release_activations a
            WHERE a.environment_id = $1 AND a.write_back_branch = $2
              AND a.write_back_state = 'written'
            ORDER BY a.activated_at DESC LIMIT 1)
           UNION ALL
           (SELECT a.git_commit FROM pipeline_release_activations a
            WHERE a.tenant_id = $3 AND a.git_branch = $2 AND a.git_state = 'written'
            ORDER BY a.activated_at DESC LIMIT 1)
           """,
           [Ecto.UUID.dump!(environment_id), branch, Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: []}} ->
        {:ok, [nil]}

      {:ok, %{rows: rows}} ->
        {:ok, List.flatten(rows)}

      {:error, error} ->
        Logger.error(
          "Failed to read what tenant #{tenant_id}'s branch #{branch} was last known at: " <>
            inspect(error)
        )

        {:error, "The branch's last known commit could not be read."}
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

  # A release sent to a remote environment went live in none here: its
  # `source` names who sent it alone.
  defp files(tenant_id, environment_id, activation, connection, sent?) do
    source =
      %{
        "environment" => if(not sent?, do: environment_name(environment_id)),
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

  # A remote environment's branch now holds the release this write put
  # there: its read row (`EnvironmentGitPoll`, `seen`) says so at once, so
  # the column shows the write as the newest thing on the branch, whatever
  # the poll saw before it, and the poll finds the commit seen already.
  defp seen_written(tenant_id, branch, commit, activation) do
    case SQL.query(
           Repo,
           """
           INSERT INTO environment_git_reads
             (environment_id, tenant_id, branch, commit, state, release_id, replaced, read_at)
           SELECT e.id, e.tenant_id, e.git_branch, $3, 'seen', $4, '{}', $5 FROM environments e
           WHERE e.tenant_id = $1 AND e.git_branch = $2 AND e.location = 'remote'
           ON CONFLICT (environment_id) DO UPDATE SET branch = EXCLUDED.branch,
             commit = EXCLUDED.commit, state = 'seen', release_id = EXCLUDED.release_id,
             release_info = NULL, digest = NULL, error = NULL, replaced = '{}',
             read_at = EXCLUDED.read_at
           """,
           [
             Ecto.UUID.dump!(tenant_id),
             branch,
             commit,
             Ecto.UUID.dump!(activation.release_id),
             DateTime.utc_now()
           ]
         ) do
      {:ok, _result} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Failed to record tenant #{tenant_id}'s write to #{branch} as seen: #{inspect(error)}"
        )

        :ok
    end
  end

  defp remote?(environment_id) do
    case SQL.query(Repo, "SELECT location FROM environments WHERE id = $1", [
           Ecto.UUID.dump!(environment_id)
         ]) do
      {:ok, %{rows: [["remote"]]}} ->
        true

      {:ok, _local_or_gone} ->
        false

      {:error, error} ->
        Logger.error("Failed to read environment #{environment_id}'s location: #{inspect(error)}")
        false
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

  defp commit(environment_id, activation, sent?) do
    release = activation.release
    from = environment_name(environment_id)
    by = promoted_by(activation)
    lead = if sent?, do: ["for", from], else: ["from", from]
    made = if sent?, do: "Sent to", else: "Made live in"

    # The version and the name, as each is given; a release with neither is
    # named by its number, which this installation alone counts.
    named = Enum.reject([release.version, release.name], &(&1 in [nil, ""]))
    named = if named == [], do: ["##{release.number}"], else: named

    title =
      Enum.join(["Release" | named] ++ if(from, do: lead, else: []), " ")

    # `release.yaml`'s `source` names the installation.
    body = "#{made} #{from || "an environment"}" <> if(by, do: " by #{by}.", else: ".")

    %{message: title <> "\n\n" <> body, author: by || "Alternera"}
  end

  # Writes the git columns of activation `activation_id` (by id: each
  # activation keeps what happened to its own write): `git_*` for the
  # write to the next environment, `write_back_*` for the one back.
  defp record(:next, activation_id, state, branch, commit, error),
    do: record("git", activation_id, state, branch, commit, error)

  defp record(:back, activation_id, state, branch, commit, error),
    do: record("write_back", activation_id, state, branch, commit, error)

  defp record(prefix, activation_id, state, branch, commit, error) when is_binary(prefix) do
    case SQL.query(
           Repo,
           # A failure that knows no branch (the activation or the order
           # could not be read) keeps the one recorded when it was enqueued.
           "UPDATE pipeline_release_activations SET #{prefix}_state = $2, #{prefix}_branch = " <>
             "CASE WHEN $2 = 'failed' THEN coalesce($3, #{prefix}_branch) ELSE $3 END, " <>
             "#{prefix}_commit = $4, #{prefix}_error = $5 WHERE id = $1",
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

  defp failed(which, [tenant_id, environment_id, activation_id], branch, message) do
    Logger.error(
      "Activation #{activation_id} of tenant #{tenant_id} not written " <>
        "#{if which == :back, do: "back ", else: ""}to git branch #{branch || "?"}: #{message}"
    )

    record(which, activation_id, :failed, branch, nil, message)
    tell_pages(tenant_id)

    {title, text} =
      case which do
        :next ->
          {"Release not written to git",
           "A release made live in an environment was not written to the next one's git " <>
             "branch: "}

        :back ->
          {"Release not written back to git",
           "A release made live in an environment was not written back to its own git " <>
             "branch: "}
      end

    SystemNotifications.upsert(
      notice_reference(which, environment_id),
      :warning,
      title,
      text <> message,
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=releases",
      link_text: "View releases"
    )

    {:error, message}
  end

  defp resolve_notice(which, tenant_id, environment_id) do
    SystemNotifications.resolve(notice_reference(which, environment_id), tenant_id: tenant_id)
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

  @doc """
  The reference of the notice a failed write from `environment_id`
  raises: to the next environment's branch (`:next`) or back to its own
  (`:back`).
  """
  @spec notice_reference(:next | :back, String.t()) :: String.t()
  def notice_reference(:next, environment_id), do: "environment_git_failed:#{environment_id}"
  def notice_reference(:back, environment_id), do: "environment_git_back_failed:#{environment_id}"
end
