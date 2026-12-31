defmodule Alternera.Observatory.TestRun do
  @moduledoc """
  Stores metadata for each test run (system tests, load tests,
  protocol-conformance suites, or Maven download verification).

  For `type: :conformance` the `protocol` attribute carries the SUITE id
  (`"h2spec-reverse"`, see `Alternera.Conformance`), per-case outcomes are
  `TestResult` rows (`test_file` = case id such as `http2/5.1/2`,
  `test_name` = case title), and `config["diff"]` records how the failing
  set moved against the previous completed run of the same suite/target
  (`%{"previous_run_id", "new_failures" => [ids], "fixed" => [ids]}`).

  For `type: :download` (037) the `protocol` attribute carries the leg the run
  exercised (`"http1"` = HTTP/1.1 over TLS, or `"http2"`), only FAILING
  artifacts become `TestResult` rows (`test_file` = the artifact's path in the
  Maven repository, `test_name` = `missing` / `unexpected` / `hash_mismatch`),
  and `config["download"]` carries the summary, the direct-vs-proxy timing and
  the excluded bookkeeping patterns. See `Alternera.Download`.
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query
  require Logger

  use Ash.Resource,
    domain: Alternera.Observatory,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @doc """
  Fails THIS instance's own runs left `:running` by a restart.

  A `:running` row is owned by the instance that was executing it (`instance_id`
  is re-stamped to the executor on `:start`). On this instance's boot, any such
  row whose run started BEFORE `boot_time` is an orphan — its executing process
  died with the previous run — so it is failed immediately. Runs started after
  this boot and runs owned by OTHER instances are left untouched.

  `:pending` rows owned by this instance and created before boot are orphans
  too when no job is left to execute them, and are failed here rather than
  being left to the periodic `StuckRunCleanupWorker`. Until something fails
  such a row, `has_active_run?/2` keeps reporting a run in progress and the UI
  refuses to start a new one: the user-visible symptom is "I can't start a
  run", for the up-to-5-minutes-plus-cron-interval the periodic worker takes.

  A `:pending` run whose job is still to come is NOT an orphan. That is every
  scheduled run that pulled new code: `RestartWorker` enqueues its `TestWorker`
  and then halts the VM, so the run is `:pending` across this very boot. It is
  also a run queued behind another one, whose job was snoozed. Failing such a
  row makes its `TestWorker` skip it as no longer pending. A job left
  `executing` by the previous VM does not count: nothing resumes it.

  Runs owned by instances that died and never came back are failed by the
  cluster-wide `OrphanSweepWorker`.

  Replaces the old unconditional "fail every running/pending run on boot" task,
  which in a multi-instance deployment would kill runs executing on OTHER nodes.
  """
  def fail_own_orphaned_runs(boot_time) do
    me = Alternera.InstanceIdentity.id()
    actor = Alternera.SystemActor.new()

    case __MODULE__
         |> Ash.Query.filter(
           instance_id == ^me and
             ((status == :running and started_at < ^boot_time) or
                (status == :pending and inserted_at < ^boot_time))
         )
         |> Ash.read(actor: actor) do
      {:ok, unfinished} ->
        fail_orphans(reject_awaiting_job(unfinished, boot_time), actor)

      {:error, error} ->
        Logger.error("Observatory: failed to query orphaned runs on startup: #{inspect(error)}")
    end
  end

  defp fail_orphans([], _actor), do: :ok

  defp fail_orphans(orphans, actor) do
    Logger.warning(
      "Observatory: failing #{length(orphans)} of this instance's run(s) left unfinished by a restart"
    )

    Enum.each(orphans, fn run ->
      case fail_stuck(
             run.id,
             # Must keep the "server restart" phrase — `fail_stuck` derives
             # the failure summary from this text. Deliberately avoids the
             # "stuck in running"/"stuck in pending" phrases, which mean
             # "timed out" and belong to the periodic cleanup.
             %{
               raw_output:
                 "Marked as failed on server restart (was #{run.status} when the instance went down)"
             },
             actor: actor
           ) do
        {:ok, _} ->
          broadcast_run_completed(run.id)
          Logger.info("Observatory: marked run #{run.id} (#{run.type}) as failed")

        {:error, error} ->
          Logger.error("Observatory: failed to mark run #{run.id} as failed: #{inspect(error)}")
      end
    end)
  end

  # Drops the pending runs that a job will still execute.
  defp reject_awaiting_job(runs, boot_time) do
    awaiting = runs |> Enum.filter(&(&1.status == :pending)) |> run_ids_with_live_job(boot_time)

    {kept, orphans} = Enum.split_with(runs, &MapSet.member?(awaiting, &1.id))

    if kept != [] do
      Logger.info(
        "Observatory: #{length(kept)} pending run(s) continue after the restart: " <>
          Enum.map_join(kept, ", ", & &1.id)
      )
    end

    orphans
  end

  defp run_ids_with_live_job([], _boot_time), do: MapSet.new()

  # This instance's queue starts while the sweep may still be running, so a
  # job may already be `executing` in THIS VM; one attempted before boot died
  # with the last.
  #
  # When the jobs cannot be read, every pending run is spared: the periodic
  # `StuckRunCleanupWorker` fails the dead ones minutes later, while the
  # `:running` orphans must still be failed now, or each holds its run type
  # (and the run gate) for the 130-minute timeout.
  defp run_ids_with_live_job(runs, boot_time) do
    ids = Enum.map(runs, & &1.id)

    from(j in Oban.Job,
      where:
        j.state in ["available", "scheduled", "retryable"] or
          (j.state == "executing" and j.attempted_at >= ^boot_time),
      where: fragment("?->>'run_id' = ANY(?)", j.args, ^ids),
      select: fragment("?->>'run_id'", j.args)
    )
    |> Alternera.ObanRepo.all()
    |> MapSet.new()
  rescue
    error ->
      Logger.error(
        "Observatory: could not read the jobs of #{length(runs)} pending run(s) on startup, " <>
          "leaving them pending: #{Exception.message(error)}"
      )

      MapSet.new(runs, & &1.id)
  end

  @pubsub_topic "observatory:runs"

  @doc """
  Returns true if there is an active (pending or running) run of the given type.
  """
  def has_active_run?(type, actor \\ Alternera.SystemActor.new()) do
    case __MODULE__
         |> Ash.Query.filter(type == ^type and status in [:pending, :running])
         |> Ash.Query.limit(1)
         |> Ash.read(actor: actor) do
      {:ok, [_ | _]} ->
        true

      {:ok, []} ->
        false

      {:error, error} ->
        Logger.error("Observatory: failed to check active runs: #{inspect(error)}")
        # Fail-closed: assume a run is active to prevent concurrent runs on DB error
        true
    end
  end

  @claim_lock "observatory:run_gate"

  @doc """
  Claims the one slot an executing run holds, by starting the run.

  The check for another `:running` run and the start happen in one transaction
  under a Postgres advisory lock, so of several runs that ask at the same
  moment, on any instance sharing the database, one gets the slot. The claim
  IS the `:running` status: one left by a VM that died is failed like any
  other interrupted run, and nothing else has to be released.

  Returns `:claimed`, `:busy` (another run is executing), `:finished` (this
  run was aborted, failed or deleted while it waited) or `{:error, reason}`.
  """
  @spec claim(String.t()) :: :claimed | :busy | :finished | {:error, term()}
  def claim(run_id) do
    actor = Alternera.SystemActor.new()

    result =
      Alternera.Repo.transaction(fn ->
        Alternera.Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [@claim_lock])

        with {:ok, %{status: status}} when status in [:pending, :running] <-
               Ash.get(__MODULE__, run_id, actor: actor, error?: false),
             {:ok, []} <- other_running(run_id, actor),
             {:ok, _run} <- start(run_id, %{}, actor: actor) do
          :claimed
        else
          {:ok, [_ | _]} -> :busy
          {:ok, %__MODULE__{}} -> :finished
          {:ok, nil} -> :finished
          {:error, error} -> Alternera.Repo.rollback(error)
        end
      end)

    with {:ok, outcome} <- result, do: outcome
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, error}
  end

  defp other_running(run_id, actor) do
    __MODULE__
    |> Ash.Query.filter(status == :running and id != ^run_id)
    |> Ash.Query.limit(1)
    |> Ash.read(actor: actor)
  end

  @doc """
  Broadcasts a run completion event via PubSub.
  """
  def broadcast_run_completed(run_id) do
    Phoenix.PubSub.broadcast(
      Alternera.PubSub,
      @pubsub_topic,
      {:run_completed, run_id}
    )
  end

  postgres do
    table "observatory_test_runs"
    repo Alternera.Repo

    references do
      reference :target, on_delete: :nilify, index?: true
      reference :schedule, on_delete: :nilify, index?: true
    end
  end

  json_api do
    type "test_run"

    routes do
      base "/observatory/test-runs"
      index :api_read
      get :read
    end
  end

  code_interface do
    define :create
    define :start
    define :complete
    define :fail_stuck
    define :cancel
    define :mark_queued
    define :link_follow_on
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :type,
        :trigger,
        :protocol,
        :door,
        :pipeline_profile,
        :pipeline_mode,
        :payload,
        :config,
        :git_sha,
        :git_branch,
        :git_commit_message,
        :target_id,
        :schedule_id,
        :self_update_ran
      ]
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    update :start do
      accept []
      require_atomic? false

      change set_attribute(:status, :running)
      change set_attribute(:started_at, &DateTime.utc_now/0)
      # A running run is owned by the instance actually executing it (which, in
      # a multi-instance deployment, may differ from the creator). Re-stamp so
      # orphan cleanup targets the right owner.
      change set_attribute(:instance_id, &Alternera.InstanceIdentity.id/0)
    end

    update :fail_stuck do
      accept [:raw_output]
      require_atomic? false

      change {Alternera.Observatory.Changes.RepairText, fields: [:raw_output]}

      change set_attribute(:status, :failed)
      change set_attribute(:finished_at, &DateTime.utc_now/0)

      change fn changeset, _context ->
        status = Ash.Changeset.get_data(changeset, :status)

        changeset =
          if Ash.Changeset.get_attribute(changeset, :raw_output) in [nil, ""] do
            Ash.Changeset.force_change_attribute(
              changeset,
              :raw_output,
              "Marked as failed (was stuck in #{status})"
            )
          else
            changeset
          end

        raw_output = Ash.Changeset.get_attribute(changeset, :raw_output)

        summary =
          cond do
            # Restart check FIRST: the boot-sweep message contains BOTH
            # "server restart" and "(was stuck in running)", and the
            # interruption is the accurate story
            String.contains?(raw_output, "server restart") ->
              "Interrupted by server restart"

            String.contains?(raw_output, "after its parent run") ->
              "Orphaned: still running after its parent run finished"

            String.contains?(raw_output, "stuck in running") ->
              "Timed out (stuck in running)"

            String.contains?(raw_output, "stuck in pending") ->
              "Timed out (never started)"

            true ->
              "Run failed: #{String.slice(raw_output, 0, 80)}"
          end

        Ash.Changeset.force_change_attribute(changeset, :failure_summary, summary)
      end
    end

    # A multi-protocol download batch (037) creates its second run only after
    # the first has completed, so the link back is written afterwards rather
    # than at completion time.
    update :link_follow_on do
      accept [:config]
      require_atomic? false
    end

    # Recorded when a run has to wait for the instance to be free. The janitor
    # reads it to tell a run that is QUEUED from one that is stuck: both sit
    # `:pending`, and only this says the difference out loud.
    update :mark_queued do
      change fn changeset, _ ->
        config = Ash.Changeset.get_data(changeset, :config) || %{}
        Ash.Changeset.force_change_attribute(changeset, :config, Map.put(config, "queued", true))
      end

      require_atomic? false
    end

    # Operator-requested abort. Separate from :fail_stuck (which is the
    # janitor's verdict on a run nobody is watching) because a cancelled run
    # did not fail: somebody stopped it on purpose, and the history should say
    # so rather than accusing the run of an error it never hit.
    update :cancel do
      argument :reason, :string, allow_nil?: true

      change set_attribute(:status, :cancelled)
      change set_attribute(:finished_at, &DateTime.utc_now/0)

      change fn changeset, _ ->
        reason = Ash.Changeset.get_argument(changeset, :reason) || "Aborted by operator"
        Ash.Changeset.force_change_attribute(changeset, :failure_summary, reason)
      end

      require_atomic? false
    end

    update :complete do
      accept [
        :status,
        :finished_at,
        :total_tests,
        :passed_count,
        :failed_count,
        :skipped_count,
        :raw_output,
        :failure_summary,
        :server_metrics,
        # Conformance runs merge their run-to-run diff into config at
        # completion (see moduledoc); callers MUST pass the full map.
        :config
      ]

      # Runner output is arbitrary bytes; a byte Postgres refuses must not
      # fail the write and strand the run at :running.
      change {Alternera.Observatory.Changes.RepairText, fields: [:raw_output, :failure_summary]}

      # A cancelled run STAYS cancelled. The worker that was executing it may
      # still complete normally — it unwinds, reads whatever the runner left
      # behind and calls this action — and without this guard that late write
      # would quietly relabel an aborted run "failed" (or even "passed"), so
      # the operator who stopped it would find no record of having done so.
      change fn changeset, _ ->
        case Ash.Changeset.get_data(changeset, :status) do
          :cancelled ->
            changeset
            |> Ash.Changeset.force_change_attribute(:status, :cancelled)
            |> Ash.Changeset.force_change_attribute(
              :failure_summary,
              Ash.Changeset.get_data(changeset, :failure_summary)
            )

          _other ->
            changeset
        end
      end

      require_atomic? false
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Runs hold the runner's raw output and the target's hosts and ports,
    # installation-wide: as `Target`, a super admin is the only person who
    # reads them directly. The Observatory's pages read as the system, behind
    # `Features.observatory_enabled?/0`; this holds the JSON:API to it.
    policy action_type(:read) do
      authorize_if actor_attribute_equals(:is_super_admin, true)
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :type, :atom do
      allow_nil? false
      constraints one_of: [:system, :load, :conformance, :download]
    end

    attribute :status, :atom do
      allow_nil? false
      default :pending
      constraints one_of: [:pending, :running, :passed, :failed, :error, :cancelled]
    end

    attribute :trigger, :atom do
      allow_nil? false
      default :scheduled
      constraints one_of: [:scheduled, :manual]
    end

    attribute :protocol, :string

    attribute :door, :string do
      public? true

      description ~s(Load run only: the front door driven, "forward" or "reverse". Nil for a run without pipeline axes.)
    end

    attribute :pipeline_profile, :string do
      public? true

      description ~s(Load run only: the pipeline profile, e.g. "none", "transform:full", "script:stream". Nil for a run without pipeline axes.)
    end

    attribute :pipeline_mode, :string do
      public? true

      description ~s(Load run only: "interpreted" or "compiled". Nil for a run without pipeline axes.)
    end

    attribute :payload, :string
    attribute :config, :map

    attribute :git_sha, :string
    attribute :git_branch, :string
    attribute :git_commit_message, :string

    attribute :started_at, :utc_datetime_usec
    attribute :finished_at, :utc_datetime_usec

    attribute :total_tests, :integer
    attribute :passed_count, :integer
    attribute :failed_count, :integer
    attribute :skipped_count, :integer

    attribute :raw_output, :string
    attribute :failure_summary, :string

    attribute :server_metrics, :map

    attribute :instance_id, :string do
      description "Stable identity of the proxy instance that owns this run (InstanceIdentity.id/0). Defaulted at create and re-stamped to the EXECUTING instance on :start, so a run left :running by a restart is failed by its owner (boot cleanup) or the cluster-wide OrphanSweepWorker (dead instance). Nil for rows written before this was added."
      default &Alternera.InstanceIdentity.id/0
    end

    attribute :self_update_ran, :boolean do
      description "027: true on the dev pull path, false when compiled-mode skip fired (FR-032). Nil = pre-027/unknown."
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :target, Alternera.Observatory.Target do
      allow_nil? true
      attribute_writable? true
    end

    belongs_to :schedule, Alternera.Observatory.Schedule do
      allow_nil? true
      attribute_writable? true
    end
  end
end
