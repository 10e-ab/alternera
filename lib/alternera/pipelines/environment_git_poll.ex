defmodule Alternera.Pipelines.EnvironmentGitPoll do
  @moduledoc """
  Reads the git branch of each environment that runs on this installation
  and imports a new release on it as ready (docs/ENVIRONMENTS_DESIGN.md,
  step 5d): the other half of `Pipelines.EnvironmentGit`, which writes it
  there from the installation before.

  The Oban cron runs this worker each minute with no arguments
  (`schedule/0`): it enqueues a read of each tenant with a git connection,
  the `environments` licence and an environment here (`location` local)
  that takes releases and has a `git_branch`, at each multiple of the
  connection's `poll_interval_seconds` that falls in the coming minute, so
  15 s reads four times a minute and 300 s once in five. The read (args
  `tenant_id`) does nothing while the tenant has Pipelines off
  (`Alternera.TenantFeatures`): the first one after it is on again takes
  what the branch then holds. Otherwise it goes through those environments one at a time, each under
  `:global.trans/2` on `{EnvironmentGitPoll, tenant, environment}`, and
  reads the environment's row (`EnvironmentGitRead`) inside it, so a read
  that waited on another sees what that one did:

    1. `Git.head/2` reads the branch's commit. None, or the commit the row
       already settled for this branch (`:imported`, `:skipped` or
       `:failed`), ends it; `read_again/2` (the Releases tab's **Read
       again**) enqueues a read that takes a failed commit afresh.
    2. A commit this installation wrote (an activation's `git_commit`, or
       its `write_back_commit` when a hotfix went back to the branch) is
       `:skipped`: the release is here already.
    3. An import saves the release's pipelines over the tenant's, so it
       would change at once what runs where saves run: with release
       control off (the default environment), or while an environment here
       follows saves, the commit is `:held` with the reason as its
       `error`, and read again on each poll until neither holds. The
       built-in Saved environment does not hold it: it shows what is saved,
       and an import is a save.
    4. `Git.read_branch/2` fetches it; a release whose files hash as the
       one imported last (`digest`) is `:skipped`, the release of a commit
       that changed only files beside it.
    5. `Hooks.import_release_files/4` imports it as the system actor, as a
       ZIP of it is: the pipelines saved as they stand on the branch, then
       one ready release, which keeps the `source` of `release.yaml`, and
       the branch and commit, in `imported_from`. The row says `:imported`
       with the release, or `:failed` with why (held instead when a reason
       to hold arose meanwhile). A pipeline edited here since the branch
       last held it (`EnvironmentReleases.branch_baselines/2`) whose
       revision the import moved is named in the row's `replaced`, and the
       notice says so: the edit stays in its history.
    6. An environment that activates on arrival makes it live there
       (`EnvironmentReleases.activate/4`); a refusal (a variable missing)
       stays on the row as its `error`, and the release stays ready.

  A read that fails or is held raises the notice
  `environment_git_read:<environment>`, resolved by the environment's
  next import or skip; every outcome tells the tenant's open pages
  (`{:pipelines_released, tenant_id}` on `pipelines:<tenant>`). A host key
  the run took, when the connection stored none, is stored as `Test
  connection` stores it.

  ## Remote environments (step 5e C)

  A remote environment with a branch (Prod, seen from the test machine)
  has its branch read in the same pass, under the same lock, and never
  imported on its own: its row is `:seen`. A commit this installation
  knows (an activation wrote it, to the next branch or to the
  environment's own, or a release was taken in from it) carries that
  release's id. Any other commit is a release made on the other
  installation (a hotfix made live on Prod and written back): the branch is
  fetched, the row keeps its `release.yaml` header as `release_info`, and
  the notice ("Release on git made elsewhere") asks for it to be taken in.
  `take_in/4`, the Releases tab's **Import**, imports it as a ready release
  as the poll would (the pipelines saved as they stand on the branch),
  unless release control is off or the branch moved since the page showed
  it, marks the row known and starts again the writes refused over it.
  Until then `EnvironmentGit` writes no release over that commit; a write
  that lands on the branch marks its commit seen itself.
  """

  # Unique inside a window shorter than the cron's minute: the cron's own
  # job (no args) must not swallow the next tick, and a slot is enqueued
  # twice only by the same minute's scheduling (another node).
  use Oban.Worker,
    queue: :git,
    max_attempts: 1,
    unique: [period: 50, keys: [:tenant_id, :slot]]

  require Logger

  alias Alternera.Licensing
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Pipelines.EnvironmentGit
  alias Alternera.Pipelines.EnvironmentReleases
  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.GitConnection
  alias Alternera.Pipelines.GitConnections
  alias Alternera.Pipelines.Hooks
  alias Alternera.Pipelines.VariableManifest
  alias Alternera.Repo
  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Ecto.Adapters.SQL

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"tenant_id" => tenant_id} = args}) do
    read(tenant_id, args["retry"])
    :ok
  end

  def perform(%Oban.Job{}), do: schedule()

  @doc """
  Enqueues the reads due in the coming minute (see the moduledoc): `:ok`,
  or `{:error, reason}` (logged) when the tenants could not be read.
  """
  @spec schedule(DateTime.t()) :: :ok | {:error, term()}
  def schedule(now \\ DateTime.utc_now()) do
    if Licensing.feature_enabled?(:environments) do
      with {:ok, tenants} <- polled_tenants() do
        minute = div(DateTime.to_unix(now), 60) * 60

        for {tenant_id, interval} <- tenants,
            not turned_off?(tenant_id),
            slot <- slots(minute, interval) do
          enqueue(tenant_id, slot, max(slot - DateTime.to_unix(now), 0))
        end

        :ok
      end
    else
      :ok
    end
  end

  # What a branch brings is a release.
  defp turned_off?(tenant_id),
    do: Enum.any?([:pipelines, :releases], &TenantFeatures.off?(tenant_id, &1))

  @doc false
  # The multiples of `interval` seconds in the minute from `minute` (Unix
  # seconds): the times a read is due.
  @spec slots(integer(), pos_integer()) :: [integer()]
  def slots(minute, interval) do
    first = div(minute + interval - 1, interval) * interval
    Enum.take_while(Stream.iterate(first, &(&1 + interval)), &(&1 < minute + 60))
  end

  defp enqueue(tenant_id, slot, delay) do
    case %{tenant_id: tenant_id, slot: slot} |> new(schedule_in: delay) |> Oban.insert() do
      {:ok, _job} ->
        :ok

      {:error, error} ->
        Logger.error("Could not enqueue the git read of tenant #{tenant_id}: #{inspect(error)}")
    end
  end

  defp polled_tenants do
    case SQL.query(
           Repo,
           """
           SELECT c.tenant_id::text, c.poll_interval_seconds FROM git_connections c
           WHERE EXISTS (SELECT 1 FROM environments e WHERE e.tenant_id = c.tenant_id
             AND e.source = 'releases' AND e.git_branch IS NOT NULL)
           """,
           []
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, fn [tenant_id, interval] -> {tenant_id, interval} end)}

      {:error, error} ->
        Logger.error("Failed to read the tenants whose git branches to read: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc """
  Enqueues a read of tenant `tenant_id` that takes the commit of
  environment `environment_id`'s branch afresh, even one whose import
  failed. `:ok`, or `{:error, reason}` (logged).
  """
  @spec read_again(String.t(), String.t()) :: :ok | {:error, term()}
  def read_again(tenant_id, environment_id) do
    %{tenant_id: tenant_id, retry: environment_id, slot: "retry-#{System.unique_integer()}"}
    |> new()
    |> Oban.insert()
    |> case do
      {:ok, _job} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Could not enqueue a new read of environment #{environment_id}'s branch: " <>
            inspect(error)
        )

        {:error, error}
    end
  end

  @doc """
  Reads the branch of each of tenant `tenant_id`'s environments that run
  here, take releases and have one (see the moduledoc); `retry`, an
  environment's id, takes its commit afresh. Always `:ok`: each
  environment's outcome is on its row, and a failure is logged and raised
  as a notice.
  """
  @spec read(String.t(), String.t() | nil) :: :ok
  def read(tenant_id, retry \\ nil) do
    with true <- Licensing.feature_enabled?(:environments),
         false <- turned_off?(tenant_id),
         {:ok, %GitConnection{} = connection} <-
           GitConnections.get(tenant_id, actor: SystemActor.new()),
         {:ok, environments} <- environments(tenant_id) do
      # A host key the first read took is checked by the next ones.
      Enum.reduce(environments, connection, fn environment, connection ->
        :global.trans({{__MODULE__, tenant_id, environment.id}, self()}, fn ->
          read_one(tenant_id, environment, connection, retry)
        end)
      end)
    end

    :ok
  end

  # Inside the environment's lock: its row read there, so a read that
  # waited on another sees what that one did.
  defp read_one(tenant_id, environment, connection, retry) do
    case current_read(environment.id) do
      {:ok, read} ->
        environment = Map.merge(environment, %{read: read, retry?: environment.id == retry})

        if environment.remote?,
          do: observe(tenant_id, environment, connection),
          else: read_environment(tenant_id, environment, connection)

      {:error, _logged} ->
        connection
    end
  end

  defp environments(tenant_id, only \\ nil) do
    case SQL.query(
           Repo,
           """
           SELECT e.id::text, e.name, e.git_branch, e.activate_on_arrival, e.location
           FROM environments e
           WHERE e.tenant_id = $1 AND e.source = 'releases' AND e.git_branch IS NOT NULL
             AND ($2::uuid IS NULL OR e.id = $2::uuid)
           ORDER BY e.position, e.name
           """,
           [Ecto.UUID.dump!(tenant_id), only && Ecto.UUID.dump!(only)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         for [id, name, branch, on_arrival, location] <- rows do
           %{
             id: id,
             name: name,
             branch: branch,
             activate_on_arrival: on_arrival,
             remote?: location == "remote"
           }
         end}

      {:error, error} ->
        Logger.error(
          "Failed to read tenant #{tenant_id}'s environments on git: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # The environment's row as it stands, under the lock: nil before any.
  defp current_read(environment_id) do
    case SQL.query(
           Repo,
           "SELECT commit, state, digest, branch, error, replaced, release_info " <>
             "FROM environment_git_reads WHERE environment_id = $1",
           [Ecto.UUID.dump!(environment_id)]
         ) do
      {:ok, %{rows: [[commit, state, digest, branch, error, replaced, info]]}} ->
        {:ok,
         %{
           commit: commit,
           state: state,
           digest: digest,
           branch: branch,
           error: error,
           replaced: replaced,
           release_info: info
         }}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error("Failed to read environment #{environment_id}'s git read: #{inspect(error)}")
        {:error, error}
    end
  end

  # The connection, with the host key taken when it had none.
  defp read_environment(tenant_id, environment, connection) do
    case Git.head(connection, environment.branch) do
      {:ok, nil, known_hosts} ->
        took(connection, known_hosts)

      {:ok, commit, known_hosts} ->
        connection = took(connection, known_hosts)

        if settled?(environment, commit),
          do: connection,
          else: arrived(tenant_id, environment, connection, commit)

      {:error, message} ->
        unread(tenant_id, environment, message)
        connection
    end
  end

  defp took(connection, nil), do: connection

  defp took(connection, known_hosts) do
    case GitConnections.record_known_hosts(connection, known_hosts) do
      :ok -> %{connection | known_hosts: known_hosts}
      {:error, _logged} -> connection
    end
  end

  # A commit dealt with for good on this branch; one held is read again,
  # and a failed one when asked to.
  defp settled?(%{retry?: true}, _commit), do: false

  defp settled?(%{branch: branch, read: %{commit: commit, branch: branch, state: state}}, commit),
    do: state in ["imported", "skipped", "failed"]

  defp settled?(_environment, _commit), do: false

  defp arrived(tenant_id, environment, connection, commit) do
    cond do
      written_here?(tenant_id, commit) ->
        skip(tenant_id, environment, commit, digest(environment))
        connection

      reason = hold_reason(tenant_id) ->
        hold(tenant_id, environment, commit, reason)
        connection

      true ->
        fetch(tenant_id, environment, connection)
    end
  end

  # Why an import would change at once what runs here, or nil.
  defp hold_reason(tenant_id) do
    cond do
      SettingsCache.get_setting(tenant_id, :release_control, false) != true ->
        "Release control is off, so importing it would make its pipelines live at once."

      (saves = saves_environments(tenant_id)) != [] ->
        "#{Enum.join(saves, ", ")} #{if length(saves) == 1, do: "follows", else: "follow"} " <>
          "saves, so importing it would change what #{if length(saves) == 1, do: "it runs", else: "they run"} at once."

      true ->
        nil
    end
  end

  # Saved, built in, is left out: what is saved is all it ever shows.
  defp saves_environments(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT name FROM environments WHERE tenant_id = $1 AND location = 'local' AND " <>
             "source = 'saves' AND NOT builtin ORDER BY position, name",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        List.flatten(rows)

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id}'s environments: #{inspect(error)}")
        []
    end
  end

  defp written_here?(tenant_id, commit) do
    case SQL.query(
           Repo,
           "SELECT 1 FROM pipeline_release_activations WHERE tenant_id = $1 AND " <>
             "(git_commit = $2 OR write_back_commit = $2) LIMIT 1",
           [Ecto.UUID.dump!(tenant_id), commit]
         ) do
      {:ok, %{rows: rows}} ->
        rows != []

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id}'s git writes: #{inspect(error)}")
        false
    end
  end

  defp hold(tenant_id, environment, commit, reason) do
    branch = environment.branch

    unless match?(
             %{commit: ^commit, state: "held", branch: ^branch, error: ^reason},
             environment.read
           ) do
      Logger.warning(
        "Release on git branch #{branch} of tenant #{tenant_id} held at #{commit}: #{reason}"
      )

      record(tenant_id, environment, commit, :held, digest(environment), nil, reason)

      notice(
        tenant_id,
        environment,
        "Release on git held",
        "A release arrived on #{branch} for #{environment.name} and waits there: " <>
          reason <> " It is imported once that no longer holds."
      )
    end
  end

  defp fetch(tenant_id, environment, connection) do
    case Git.read_branch(connection, environment.branch) do
      {:ok, %{commit: nil, known_hosts: known_hosts}} ->
        took(connection, known_hosts)

      {:ok, %{commit: commit, files: files, known_hosts: known_hosts}} ->
        digest = files_digest(files)

        if digest == digest(environment),
          do: skip(tenant_id, environment, commit, digest),
          else: import(tenant_id, environment, commit, files, digest)

        took(connection, known_hosts)

      {:error, message} ->
        unread(tenant_id, environment, message)
        connection
    end
  end

  # Nothing new to import: the edits the last import saved over stay named
  # (on the row and in the notice) until the next import.
  defp skip(tenant_id, environment, commit, digest) do
    kept = kept_replaced(environment)
    record(tenant_id, environment, commit, :skipped, digest, nil, nil, kept)
    replaced_notice(tenant_id, environment, kept)
  end

  defp kept_replaced(%{branch: branch, read: %{branch: branch, state: state, replaced: replaced}})
       when state in ["imported", "skipped"],
       do: replaced

  defp kept_replaced(_environment), do: []

  defp import(tenant_id, environment, commit, files, digest) do
    edited = edited(tenant_id, environment)
    git = %{branch: environment.branch, commit: commit}

    with {:ok, number} <- Hooks.import_release_files(files, tenant_id, SystemActor.new(), git),
         {:ok, release_id} <- release_id(tenant_id, number) do
      Logger.info(
        "Release ##{number} of tenant #{tenant_id} imported from git branch " <>
          "#{environment.branch} at #{commit}"
      )

      error = arrive(tenant_id, environment, release_id)
      replaced = replaced(tenant_id, edited)
      record(tenant_id, environment, commit, :imported, digest, release_id, error, replaced)
      replaced_notice(tenant_id, environment, replaced)
    else
      {:error, message} ->
        # Release control may have gone off meanwhile: the importer refuses
        # then, and the commit waits rather than fails.
        case hold_reason(tenant_id) do
          nil -> import_failed(tenant_id, environment, commit, message)
          reason -> hold(tenant_id, environment, commit, reason)
        end
    end
  end

  # The pipelines edited here since the branch last held them, id =>
  # {name, revision}: an import that moves one saves over the edit.
  defp edited(tenant_id, environment) do
    with {:ok, baselines} <-
           EnvironmentReleases.branch_baselines(tenant_id, environment.id),
         %{} = baseline <- Map.get(baselines, environment.id),
         {:ok, pipelines} <- pipelines(tenant_id) do
      for {id, name, revision} <- pipelines,
          is_integer(baseline[id]) and revision > baseline[id],
          into: %{},
          do: {id, {name, revision}}
    else
      _none_or_logged -> %{}
    end
  end

  # The edited pipelines the import moved past the revision they had.
  defp replaced(_tenant_id, edited) when map_size(edited) == 0, do: []

  defp replaced(tenant_id, edited) do
    case pipelines(tenant_id) do
      {:ok, pipelines} ->
        now = Map.new(pipelines, fn {id, _name, revision} -> {id, revision} end)

        edited
        |> Enum.filter(fn {id, {_name, revision}} -> Map.get(now, id) != revision end)
        |> Enum.map(fn {_id, {name, _revision}} -> name end)
        |> Enum.sort()

      {:error, _logged} ->
        []
    end
  end

  defp pipelines(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id::text, name, revision FROM pipelines WHERE tenant_id = $1",
           [Ecto.UUID.dump!(tenant_id)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, &List.to_tuple/1)}

      {:error, error} ->
        Logger.error("Failed to read tenant #{tenant_id}'s pipelines: #{inspect(error)}")
        {:error, error}
    end
  end

  # An import that saved over edits made here says so in a notice of its
  # own (resolved by the next import or skip); one that did not resolves
  # what was raised before.
  defp replaced_notice(tenant_id, environment, []), do: resolve_notice(tenant_id, environment)

  defp replaced_notice(tenant_id, environment, replaced) do
    Logger.warning(
      "Release from git branch #{environment.branch} of tenant #{tenant_id} saved over edits " <>
        "made here to #{Enum.join(replaced, ", ")}"
    )

    notice(
      tenant_id,
      environment,
      "Release on git replaced edits",
      "The release imported from #{environment.branch} for #{environment.name} saved over " <>
        "edits made here to #{Enum.join(replaced, ", ")}. Each edit stays in its " <>
        "pipeline's history."
    )
  end

  # A remote environment's branch: read, never imported on its own. The
  # row says which release is on it, this installation's (written here or
  # taken in) by id, another's by its header, with a notice.
  defp observe(tenant_id, environment, connection) do
    case Git.head(connection, environment.branch) do
      {:ok, nil, known_hosts} ->
        took(connection, known_hosts)

      {:ok, commit, known_hosts} ->
        connection = took(connection, known_hosts)

        if seen?(environment, commit),
          do: connection,
          else: see(tenant_id, environment, connection, commit)

      {:error, message} ->
        unread(tenant_id, environment, message)
        connection
    end
  end

  defp seen?(%{retry?: true}, _commit), do: false

  defp seen?(%{branch: branch, read: %{commit: commit, branch: branch, state: "seen"}}, commit),
    do: true

  defp seen?(_environment, _commit), do: false

  defp see(tenant_id, environment, connection, commit) do
    case known_release(tenant_id, environment.branch, commit) do
      {:ok, release_id} when is_binary(release_id) ->
        record(tenant_id, environment, commit, :seen, nil, release_id, nil)
        resolve_notice(tenant_id, environment)
        connection

      {:ok, nil} ->
        case Git.read_branch(connection, environment.branch) do
          {:ok, %{commit: nil, known_hosts: known_hosts}} ->
            took(connection, known_hosts)

          {:ok, %{commit: commit, files: files, known_hosts: known_hosts}} ->
            info = release_info(files)
            record(tenant_id, environment, commit, :seen, nil, nil, nil, [], info)
            elsewhere_notice(tenant_id, environment, info)
            took(connection, known_hosts)

          {:error, message} ->
            unread(tenant_id, environment, message)
            connection
        end

      {:error, _logged} ->
        connection
    end
  end

  # The release this installation knows a commit of `branch` by: one it
  # wrote there (to the next environment's branch or back to its own), or
  # one it took in from that commit.
  defp known_release(tenant_id, branch, commit) do
    case SQL.query(
           Repo,
           """
           (SELECT release_id::text FROM pipeline_release_activations
            WHERE tenant_id = $1 AND ((git_commit = $2 AND git_branch = $3)
              OR (write_back_commit = $2 AND write_back_branch = $3))
            ORDER BY activated_at DESC LIMIT 1)
           UNION ALL
           (SELECT id::text FROM pipeline_releases
            WHERE tenant_id = $1 AND imported_from->'git'->>'commit' = $2
              AND imported_from->'git'->>'branch' = $3
            ORDER BY number DESC LIMIT 1)
           """,
           [Ecto.UUID.dump!(tenant_id), commit, branch]
         ) do
      {:ok, %{rows: [[release_id] | _rest]}} ->
        {:ok, release_id}

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, error} ->
        Logger.error(
          "Failed to read which release of tenant #{tenant_id} is at #{commit}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  # What `release.yaml` says of the release: the fields a column shows.
  defp release_info(files) do
    case Hooks.release_header(files) do
      {:ok, header} -> Map.take(header, ["name", "number", "version", "source", "exported_at"])
      {:error, _logged} -> %{}
    end
  end

  @doc "How a release on a branch names itself, from its `release.yaml` header."
  @spec release_label(map()) :: String.t()
  def release_label(info) do
    case Enum.reject([info["version"], info["name"]], &(&1 in [nil, ""])) do
      [] -> "a release"
      named -> Enum.join(["release" | named], " ")
    end
  end

  @doc "Where and by whom a release on a branch was made live, from its header."
  @spec release_origin(map()) :: String.t() | nil
  def release_origin(info) do
    source = info["source"] || %{}

    case {source["environment"], source["promoted_by"]} do
      {nil, nil} -> nil
      {environment, nil} -> "made live in #{environment}"
      {nil, by} -> "made live by #{by}"
      {environment, by} -> "made live in #{environment} by #{by}"
    end
  end

  defp elsewhere_notice(tenant_id, environment, info) do
    origin = release_origin(info)

    Logger.info(
      "Git branch #{environment.branch} of tenant #{tenant_id} holds #{release_label(info)} " <>
        "this installation did not make"
    )

    notice(
      tenant_id,
      environment,
      "Release on git made elsewhere",
      "#{environment.branch} of #{environment.name} holds #{release_label(info)}" <>
        if(origin, do: ", #{origin},", else: "") <>
        " which this installation did not make. Import it from the Releases tab to take " <>
        "it in."
    )
  end

  @doc """
  Takes in, as `actor`, the release on the branch of remote environment
  `environment_id` (a hotfix made live there): imported as a ready release
  as the poll imports one (`Hooks.import_release_files/4`), its branch and
  commit kept, and the environment's row says it is known here. `commit`
  is the commit the user was shown: a branch that moved since is not
  imported. Refused while release control is off, which would make the
  pipelines live at once, as the poll holds an import then. Writes
  refused over the release are started again
  (`EnvironmentGit.resend_failed/2`). `{:ok, release_number}`, or
  `{:error, message}` (logged).
  """
  @spec take_in(String.t(), String.t(), term(), String.t()) ::
          {:ok, pos_integer()} | {:error, String.t()}
  def take_in(tenant_id, environment_id, actor, commit) do
    with true <- Licensing.feature_enabled?(:environments) || {:error, "Not licensed."},
         true <- release_control?(tenant_id),
         {:ok, %GitConnection{} = connection} <-
           GitConnections.get(tenant_id, actor: SystemActor.new()),
         {:ok, [%{remote?: true} = environment]} <- environments(tenant_id, environment_id) do
      :global.trans({{__MODULE__, tenant_id, environment.id}, self()}, fn ->
        take_in_locked(tenant_id, environment, connection, actor, commit)
      end)
    else
      {:ok, nil} ->
        {:error, "No git connection is set up."}

      {:ok, _not_remote} ->
        Logger.warning(
          "Environment #{environment_id} of tenant #{tenant_id} has no remote branch to take in"
        )

        {:error, "The environment has no branch of another installation."}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, _logged} ->
        {:error, "The git connection could not be read."}
    end
  end

  defp release_control?(tenant_id) do
    if SettingsCache.get_setting(tenant_id, :release_control, false) == true do
      true
    else
      Logger.warning(
        "Release on a git branch of tenant #{tenant_id} not taken in: release control is off"
      )

      {:error,
       "Release control is off, so importing it would make its pipelines live at once. " <>
         "Turn release control on first."}
    end
  end

  defp take_in_locked(tenant_id, environment, connection, actor, shown) do
    with {:ok, %{commit: commit, files: files} = read} when is_binary(commit) <-
           Git.read_branch(connection, environment.branch),
         _connection = took(connection, read.known_hosts),
         :ok <- same_commit(environment, shown, commit),
         git = %{branch: environment.branch, commit: commit},
         {:ok, number} <- Hooks.import_release_files(files, tenant_id, actor, git),
         {:ok, release_id} <- release_id(tenant_id, number) do
      Logger.info(
        "Release ##{number} of tenant #{tenant_id} taken in from git branch " <>
          "#{environment.branch} at #{commit}"
      )

      record(tenant_id, environment, commit, :seen, nil, release_id, nil, [], release_info(files))
      resolve_notice(tenant_id, environment)
      EnvironmentGit.resend_failed(tenant_id, environment.branch)
      {:ok, number}
    else
      {:ok, %{commit: nil}} ->
        {:error, "#{environment.branch} does not exist."}

      {:error, message} ->
        Logger.warning(
          "Release on git branch #{environment.branch} of tenant #{tenant_id} not taken in: " <>
            message
        )

        {:error, message}
    end
  end

  defp same_commit(_environment, commit, commit), do: :ok

  defp same_commit(environment, _shown, _commit) do
    {:error,
     "#{environment.branch} has moved since it was read: wait for the next read and import " <>
       "the release it shows."}
  end

  defp import_failed(tenant_id, environment, commit, message) do
    Logger.error(
      "Release on git branch #{environment.branch} of tenant #{tenant_id} not imported " <>
        "at #{commit}: #{message}"
    )

    # The digest stays the last import's: a later commit with the same
    # release is not taken for it.
    record(tenant_id, environment, commit, :failed, digest(environment), nil, message)

    notice(
      tenant_id,
      environment,
      "Release on git not imported",
      "The release on #{environment.branch} for #{environment.name} was not imported: " <>
        message
    )
  end

  defp release_id(tenant_id, number) do
    case SQL.query(
           Repo,
           "SELECT id::text FROM pipeline_releases WHERE tenant_id = $1 AND number = $2",
           [Ecto.UUID.dump!(tenant_id), number]
         ) do
      {:ok, %{rows: [[id]]}} ->
        {:ok, id}

      other ->
        Logger.error(
          "Failed to find release ##{number} of tenant #{tenant_id}: #{inspect(other)}"
        )

        {:error, "The imported release could not be found."}
    end
  end

  # Made live at once when the environment says so: nil, or why not.
  defp arrive(_tenant_id, %{activate_on_arrival: false}, _release_id), do: nil

  defp arrive(tenant_id, environment, release_id) do
    case EnvironmentReleases.activate(tenant_id, release_id, environment.id, SystemActor.new()) do
      {:ok, _activation} ->
        nil

      {:error, reason} ->
        Logger.warning(
          "Release #{release_id} from git not made live in #{environment.name} of tenant " <>
            "#{tenant_id}: #{inspect(reason)}"
        )

        "Imported, but not made live: " <> refusal(reason)
    end
  end

  defp refusal({:missing_variables, items}),
    do: "it " <> VariableManifest.missing_text(items) <> "."

  defp refusal({:goes_live, text}), do: text
  defp refusal(_reason), do: "the activation was refused."

  defp unread(tenant_id, environment, message) do
    Logger.warning("Git branch #{environment.branch} of tenant #{tenant_id} not read: #{message}")

    notice(
      tenant_id,
      environment,
      "Git branch not read",
      "The branch #{environment.branch} of #{environment.name} could not be read: " <> message
    )
  end

  defp digest(%{read: %{digest: digest}}), do: digest
  defp digest(_environment), do: nil

  defp files_digest(files) do
    files
    |> Enum.sort()
    |> Enum.reduce(:crypto.hash_init(:sha256), fn {path, bytes}, hash ->
      hash
      |> :crypto.hash_update([path, 0, Integer.to_string(byte_size(bytes)), 0])
      |> :crypto.hash_update(bytes)
    end)
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp record(
         tenant_id,
         environment,
         commit,
         state,
         digest,
         release_id,
         error,
         replaced \\ [],
         release_info \\ nil
       ) do
    case SQL.query(
           Repo,
           """
           INSERT INTO environment_git_reads
             (environment_id, tenant_id, branch, commit, state, digest, release_id, error,
              replaced, release_info, read_at)
           VALUES ($1, $2, $8, $3, $4, $5, $6, $7, $9, $10, $11)
           ON CONFLICT (environment_id) DO UPDATE SET branch = EXCLUDED.branch,
             commit = EXCLUDED.commit, state = EXCLUDED.state, digest = EXCLUDED.digest,
             release_id = EXCLUDED.release_id, error = EXCLUDED.error,
             replaced = EXCLUDED.replaced, release_info = EXCLUDED.release_info,
             read_at = EXCLUDED.read_at
           """,
           [
             Ecto.UUID.dump!(environment.id),
             Ecto.UUID.dump!(tenant_id),
             commit,
             Atom.to_string(state),
             digest,
             release_id && Ecto.UUID.dump!(release_id),
             error,
             environment.branch,
             replaced,
             release_info,
             # The application's clock, as activations' `activated_at`: the
             # column compares the two (`EnvironmentReleases.overview/1`).
             DateTime.utc_now()
           ]
         ) do
      {:ok, _result} ->
        tell_pages(tenant_id)

      {:error, error} ->
        Logger.error(
          "Failed to record the git read of environment #{environment.id}: #{inspect(error)}"
        )
    end

    :ok
  end

  defp notice(tenant_id, environment, title, message) do
    SystemNotifications.upsert(notice_reference(environment.id), :warning, title, message,
      tenant_id: tenant_id,
      category: :system,
      link: "/pipelines?pipelines_tab=releases",
      link_text: "View releases"
    )

    tell_pages(tenant_id)
  end

  defp resolve_notice(tenant_id, environment) do
    SystemNotifications.resolve(notice_reference(environment.id), tenant_id: tenant_id)
    :ok
  end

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
          "Failed to tell tenant #{tenant_id}'s pages of a git read: #{inspect(error)}"
        )
    end
  end

  @doc "The reference of the notice a read of `environment_id`'s branch raises."
  @spec notice_reference(String.t()) :: String.t()
  def notice_reference(environment_id), do: "environment_git_read:#{environment_id}"
end
