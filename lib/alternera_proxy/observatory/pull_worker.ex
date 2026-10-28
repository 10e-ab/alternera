defmodule AlterneraProxy.Observatory.PullWorker do
  @moduledoc """
  Oban worker that checks for new code, pulls if needed, and kicks off the test worker chain.

  Flow:
  1. `git fetch` to check for new commits
  2. If no new commits: create TestRun, enqueue TestWorker directly
  3. If new commits: `git pull`, `mix deps.get`, `mix compile`, enqueue RestartWorker

  Respects the :observatory_enabled feature flag. When disabled, returns :ok immediately.
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 3,
    unique: [period: 300, states: :incomplete]

  require Ash.Query
  require Logger

  alias AlterneraProxy.Observatory.LocalTargetSeeder
  alias AlterneraProxy.Observatory.RestartWorker
  alias AlterneraProxy.Observatory.Schedule
  alias AlterneraProxy.Observatory.Target
  alias AlterneraProxy.Observatory.TestRun
  alias AlterneraProxy.Observatory.TestWorker

  @valid_test_types ~w(system load conformance download)

  @doc """
  True when this deployment can self-update: the source root is a git
  checkout AND `mix` is on PATH. A compiled release satisfies neither, so
  the pull → deps → compile → restart chain is skipped there (027, D4).
  """
  def self_update_capable?(root, find_executable \\ &System.find_executable/1) do
    # Review findings on PR #70:
    # - a runner-bundle manifest is authoritative "this is a baked release" —
    #   never self-update one, even if a .git dir and mix leaked into the image
    # - File.exists?, not File.dir?: in a git WORKTREE checkout .git is a
    #   file (gitdir: ...), and worktree deployments are fully git-capable
    # - git binary too: a mix-without-git environment would otherwise raise
    #   inside System.cmd("git", ...) instead of taking the skip path
    is_nil(AlterneraProxy.Observatory.runner_manifest()) and
      File.exists?(Path.join(root, ".git")) and
      find_executable.("mix") != nil and
      find_executable.("git") != nil
  end

  # Overridable in tests; a release could also point this at a checkout.
  defp source_root do
    AlterneraProxy.ScopedEnv.get(:observatory_source_root) || File.cwd!()
  end

  # Every job this worker enqueues runs on THIS instance. Beyond keeping run
  # broadcasts and live output on the node whose tab is watching, it is a
  # correctness requirement for the self-update chain: the git pull, deps and
  # compile happen on this instance's filesystem, so the TestWorker that
  # exercises that code — and the RestartWorker that reboots into it — must
  # not land on a different node. See `Observatory.instance_queue/0`.
  defp instance_queue, do: AlterneraProxy.Observatory.instance_queue()

  @impl Oban.Worker
  def perform(%Oban.Job{args: args, attempt: attempt}) do
    if AlterneraProxy.Features.observatory_enabled?() do
      do_perform(args, attempt)
    else
      :ok
    end
  end

  defp do_perform(args, attempt) do
    test_type = Map.get(args, "test_type", "system")
    trigger = if Map.get(args, "trigger") == "manual", do: :manual, else: :scheduled
    load_config = Map.take(args, AlterneraProxy.Observatory.run_config_keys())
    type_atom = parse_test_type(test_type)

    cond do
      is_nil(type_atom) ->
        {:error, {:unknown_test_type, test_type}}

      TestRun.has_active_run?(type_atom) ->
        log_skip(trigger, test_type)
        :ok

      true ->
        case resolve_target(args) do
          {:ok, target} ->
            ctx = %{
              test_type: test_type,
              trigger: trigger,
              load_config: load_config,
              target: target,
              schedule_id: Map.get(args, "schedule_id"),
              triggered_by: Map.get(args, "triggered_by")
            }

            dispatch_run(ctx, attempt)

          {:error, reason} ->
            Logger.error("Observatory PullWorker: cannot resolve target: #{inspect(reason)}")
            {:error, reason}
        end
    end
  end

  # A scheduled tick that finds a run active is routine. A MANUAL trigger
  # dropped here is not: no row is created, so to the operator the click did
  # nothing. Say so loudly, and name the run holding the slot — a row left
  # :running by a lost completion once blocked every trigger this way for
  # two hours.
  defp log_skip(:scheduled, test_type) do
    Logger.info("Observatory PullWorker: skipping #{test_type} - already has an active run")
  end

  defp log_skip(:manual, test_type) do
    Logger.warning(
      "Observatory PullWorker: dropped a manual #{test_type} trigger - an active " <>
        "#{test_type} run holds the slot: #{active_run_ids(test_type)}"
    )
  end

  defp active_run_ids(test_type) do
    type_atom = parse_test_type(test_type)

    case TestRun
         |> Ash.Query.filter(type == ^type_atom and status in [:pending, :running])
         |> Ash.read(actor: AlterneraProxy.SystemActor.new()) do
      {:ok, runs} ->
        Enum.map_join(runs, ", ", &"#{&1.id} (#{&1.status}, started #{&1.started_at})")

      {:error, error} ->
        Logger.error("Observatory PullWorker: failed to list active runs: #{inspect(error)}")
        "unknown"
    end
  end

  defp parse_test_type("system"), do: :system
  defp parse_test_type("load"), do: :load
  defp parse_test_type("conformance"), do: :conformance
  defp parse_test_type("download"), do: :download

  defp parse_test_type(other) do
    Logger.error("Observatory PullWorker: unknown test type #{inspect(other)}")
    nil
  end

  defp dispatch_run(ctx, attempt) do
    root = source_root()

    cond do
      not self_update_capable?(root) ->
        Logger.info(
          "Observatory PullWorker: compiled deployment detected (no git checkout/mix at #{root}), skipping self-update"
        )

        handle_no_changes(ctx, release_git_info(), false)

      ctx.trigger == :manual ->
        do_manual_run(ctx, root, attempt)

      true ->
        do_scheduled_run(ctx, root, attempt)
    end
  end

  # Resolves the target for this run: explicit target_id arg, else the local
  # target (seeding it on the fly if this deployment never booted with
  # Observatory enabled before).
  defp resolve_target(%{"target_id" => target_id}) when is_binary(target_id) do
    case Ash.get(Target, target_id, actor: AlterneraProxy.SystemActor.new(), error?: false) do
      {:ok, %Target{} = target} -> {:ok, target}
      {:ok, nil} -> {:error, {:target_not_found, target_id}}
      {:error, error} -> {:error, error}
    end
  end

  defp resolve_target(_args) do
    case Target
         |> Ash.Query.filter(is_local == true)
         |> Ash.Query.limit(1)
         |> Ash.read(actor: AlterneraProxy.SystemActor.new()) do
      {:ok, [target | _]} -> {:ok, target}
      {:ok, []} -> LocalTargetSeeder.seed()
      {:error, error} -> {:error, error}
    end
  end

  # Git identity for runs on a deployment without a git checkout: the runner
  # manifest carries the SHA/branch baked at image build.
  defp release_git_info do
    manifest = AlterneraProxy.Observatory.runner_manifest() || %{}

    %{
      sha: Map.get(manifest, "git_sha", "unknown"),
      branch: Map.get(manifest, "git_branch", "release"),
      message: ""
    }
  end

  # Manual triggers skip git fetch/pull and run tests directly against current code.
  defp do_manual_run(ctx, project_root, attempt) do
    dirty? = git_has_uncommitted_changes?(project_root)

    case get_git_info(project_root, dirty?) do
      {:ok, git_info} ->
        handle_no_changes(ctx, git_info, true)

      {:error, reason} ->
        Logger.error("Observatory PullWorker (manual) failed: #{inspect(reason)}")

        if attempt >= 3 do
          create_error_notification(reason)
        end

        {:error, reason}
    end
  end

  # Scheduled triggers check for new code, pull if needed, then run tests.
  defp do_scheduled_run(ctx, project_root, attempt) do
    ssh_env = git_ssh_env()
    dirty? = git_has_uncommitted_changes?(project_root)

    fetch_ok = git_fetch_safe(project_root, ssh_env)

    with {:ok, has_changes} <- check_for_changes_safe(project_root, fetch_ok),
         {:ok, git_info} <- get_git_info(project_root, dirty?) do
      if has_changes do
        handle_new_code(ctx, project_root, git_info, ssh_env, dirty?)
      else
        handle_no_changes(ctx, git_info, true)
      end
    else
      {:error, reason} ->
        Logger.error("Observatory PullWorker failed: #{inspect(reason)}")

        if attempt >= 3 do
          create_error_notification(reason)
        end

        {:error, reason}
    end
  end

  defp handle_new_code(ctx, project_root, git_info, ssh_env, dirty?) do
    Logger.info("Observatory: new commits detected, pulling changes")

    case git_pull(project_root, ssh_env) do
      {:ok, _} ->
        # Pull succeeded — finish the update (deps + compile) and restart the
        # app onto the new code before running the tests.
        finish_update_and_run(ctx, project_root, dirty?)

      {:error, reason} ->
        # We detected new commits but could NOT pull them (dirty working tree,
        # a wedged rebase, fetch/auth trouble, etc.). Rather than discard the
        # job and go dark — leaving the Observatory with no runs for hours/days
        # while the repo is stuck — fall back to running the tests against the
        # CURRENT checked-out code, and flag the run STALE so the branch shown
        # in the UI makes the stuck/old-code state obvious to the user.
        Logger.warning(
          "Observatory: git pull failed (#{inspect(reason)}); running #{ctx.test_type} tests " <>
            "against current code and marking the run STALE"
        )

        handle_no_changes(ctx, mark_git_info_stale(git_info), true)
    end
  end

  # Post-pull path: bring deps + build current, then restart onto the new code.
  defp finish_update_and_run(ctx, project_root, dirty?) do
    with {:ok, _} <- run_deps_get(project_root),
         {:ok, _} <- run_compile(project_root),
         {:ok, updated_git_info} <- get_git_info(project_root, dirty?),
         {:ok, run} <- create_test_run(ctx, updated_git_info, true) do
      broadcast_run_created(run.id)

      Logger.info("Observatory: enqueuing RestartWorker for run #{run.id}")

      restart_args =
        Map.merge(ctx.load_config, %{"run_id" => run.id, "test_type" => ctx.test_type})

      case restart_args
           |> RestartWorker.new(schedule_in: 10, queue: instance_queue())
           |> Oban.insert() do
        {:ok, _job} ->
          :ok

        {:error, error} ->
          Logger.error(
            "Observatory PullWorker: failed to enqueue RestartWorker for run #{run.id}: #{inspect(error)}"
          )

          fail_run(run.id, "Failed to enqueue RestartWorker: #{inspect(error)}")
          {:error, error}
      end
    else
      {:error, reason} ->
        Logger.error("Observatory PullWorker: failed after git pull: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Annotate the branch label so a run executed on stale code (because the pull
  # failed) is unmistakable in the Observatory UI. Mirrors the existing
  # "(dirty)" convention from `get_git_info/2`. Idempotent.
  defp mark_git_info_stale(%{branch: branch} = git_info) do
    if String.contains?(branch, "STALE") do
      git_info
    else
      %{git_info | branch: "#{branch} — STALE (pull failed)"}
    end
  end

  defp handle_no_changes(ctx, git_info, self_update_ran) do
    Logger.info("Observatory: running #{ctx.test_type} tests directly")

    case create_test_run(ctx, git_info, self_update_ran) do
      {:ok, run} ->
        broadcast_run_created(run.id)

        Logger.info("Observatory: enqueuing TestWorker for run #{run.id}")

        worker_args =
          Map.merge(ctx.load_config, %{"run_id" => run.id, "test_type" => ctx.test_type})

        case worker_args
             |> TestWorker.new(queue: instance_queue())
             |> Oban.insert() do
          {:ok, _job} ->
            :ok

          {:error, error} ->
            Logger.error(
              "Observatory PullWorker: failed to enqueue TestWorker for run #{run.id}: #{inspect(error)}"
            )

            fail_run(run.id, "Failed to enqueue TestWorker: #{inspect(error)}")
            {:error, error}
        end

      {:error, reason} ->
        Logger.error("Observatory PullWorker: failed to create test run: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp create_test_run(%{test_type: test_type} = ctx, git_info, self_update_ran)
       when test_type in @valid_test_types do
    type =
      case test_type do
        "system" -> :system
        "load" -> :load
        "conformance" -> :conformance
        "download" -> :download
      end

    config = %{"target_snapshot" => TestWorker.target_snapshot(ctx.target)}

    # Manual-run attribution (027 option B hardening): which key/user asked
    # for this run, surfaced in run history via the config map.
    config =
      case ctx.triggered_by do
        %{} = triggered_by -> Map.put(config, "triggered_by", triggered_by)
        _ -> config
      end

    # What the run was ASKED to execute, recorded ON the row.
    #
    # ⚠️ Load protocols and system test files travel in the Oban job's args,
    # which the UI cannot see — so a queued run could not say what it was going
    # to run, and an earlier version of the run list guessed. Storing the
    # request here is what lets a row name itself before it has split into
    # per-protocol children.
    config = Map.merge(config, run_request(type, ctx.load_config))

    # Conformance runs carry their suite in `protocol` (TestRun moduledoc).
    # An unknown suite is refused here rather than at execution time, so the
    # run never exists in a half-configured state. A multi-suite trigger
    # (`suites`) creates the FIRST suite's run here; TestWorker creates the
    # follow-on runs for the rest, one per suite, and runs them in order.
    with {:ok, protocol, config} <- run_protocol(type, ctx.load_config, config),
         {:ok, run} <-
           TestRun.create(
             %{
               type: type,
               protocol: protocol,
               trigger: ctx.trigger,
               git_sha: git_info.sha,
               git_branch: git_info.branch,
               git_commit_message: git_info.message,
               target_id: ctx.target.id,
               schedule_id: ctx.schedule_id,
               self_update_ran: self_update_ran,
               config: config
             },
             actor: AlterneraProxy.SystemActor.new()
           ) do
      record_schedule_run(ctx.schedule_id, run.id)
      {:ok, run}
    end
  end

  defp run_request(:load, load_config),
    do: Map.take(load_config, ["protocols", "payloads", "methods"])

  defp run_request(:system, load_config), do: Map.take(load_config, ["test_files"])
  # Conformance and download record their own request in run_protocol/3.
  defp run_request(_type, _load_config), do: %{}

  defp run_protocol(:conformance, load_config, config) do
    suites = AlterneraProxy.Conformance.requested_suites(load_config)

    case Enum.reject(suites, &AlterneraProxy.Conformance.valid_suite?/1) do
      [] ->
        [suite | _] = suites
        config = Map.put(config, "suite", suite)

        config =
          if length(suites) > 1, do: Map.put(config, "suites", suites), else: config

        {:ok, suite, config}

      [unknown | _] ->
        Logger.error("Observatory PullWorker: unknown conformance suite #{inspect(unknown)}")
        {:error, {:unknown_conformance_suite, unknown}}
    end
  end

  # Download runs carry their leg in `protocol` the way conformance runs carry
  # their suite (TestRun moduledoc). A "both" trigger creates the FIRST leg's
  # run here and TestWorker chains the second when this one finishes, so the
  # run row never says "both" — that is a request, not a result.
  defp run_protocol(:download, load_config, config) do
    requested = Map.get(load_config, "protocol") || hd(AlterneraProxy.Download.protocols())

    protocols =
      if requested == "both",
        do: AlterneraProxy.Download.protocols(),
        else: [requested]

    case Enum.reject(protocols, &AlterneraProxy.Download.protocol?/1) do
      [] ->
        [protocol | _] = protocols
        {:ok, protocol, Map.put(config, "protocol", requested)}

      [unknown | _] ->
        Logger.error("Observatory PullWorker: unknown download protocol #{inspect(unknown)}")
        {:error, {:unknown_download_protocol, unknown}}
    end
  end

  defp run_protocol(_type, _load_config, config), do: {:ok, nil, config}

  # Points the triggering schedule at its most recent run (display metadata).
  defp record_schedule_run(nil, _run_id), do: :ok

  defp record_schedule_run(schedule_id, run_id) do
    actor = AlterneraProxy.SystemActor.new()

    with {:ok, %Schedule{} = schedule} <-
           Ash.get(Schedule, schedule_id, actor: actor, error?: false),
         {:ok, _} <-
           schedule
           |> Ash.Changeset.for_update(
             :record_run,
             %{last_run_at: DateTime.utc_now(), last_run_id: run_id},
             actor: actor
           )
           |> Ash.update() do
      :ok
    else
      {:ok, nil} ->
        :ok

      {:error, error} ->
        Logger.error(
          "Observatory PullWorker: failed to record run #{run_id} on schedule #{schedule_id}: #{inspect(error)}"
        )

        :ok
    end
  end

  # Attempts git fetch but treats failure as non-fatal.
  # Returns :ok on success, {:error, reason} on failure.
  # Either way, the job continues - fetch failures just mean we skip change detection.
  defp git_fetch_safe(project_root, ssh_env) do
    case git_fetch(project_root, ssh_env) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Observatory: git fetch failed, proceeding without change detection: #{reason}"
        )

        {:error, reason}
    end
  end

  # If fetch succeeded, check for changes normally.
  # If fetch failed, assume no changes (we can't compare local vs remote).
  defp check_for_changes_safe(project_root, :ok), do: check_for_changes(project_root)
  defp check_for_changes_safe(_project_root, {:error, _}), do: {:ok, false}

  defp git_fetch(project_root, ssh_env) do
    case System.cmd("git", ["fetch"],
           cd: project_root,
           stderr_to_stdout: true,
           env: ssh_env
         ) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, "git fetch failed (exit #{code}): #{output}"}
    end
  end

  defp check_for_changes(project_root) do
    case System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
           cd: project_root,
           stderr_to_stdout: true
         ) do
      {branch, 0} ->
        branch = String.trim(branch)

        if valid_git_ref?(branch) do
          compare_local_remote(branch, project_root)
        else
          {:error, "invalid branch name: #{inspect(branch)}"}
        end

      {output, code} ->
        {:error, "git rev-parse failed (exit #{code}): #{output}"}
    end
  end

  defp compare_local_remote(branch, project_root) do
    local_result =
      System.cmd("git", ["rev-parse", "HEAD"], cd: project_root, stderr_to_stdout: true)

    remote_result =
      System.cmd("git", ["rev-parse", "origin/#{branch}"],
        cd: project_root,
        stderr_to_stdout: true
      )

    case {local_result, remote_result} do
      {{local_sha, 0}, {remote_sha, 0}} ->
        {:ok, String.trim(local_sha) != String.trim(remote_sha)}

      other ->
        # If we can't compare (e.g., no remote tracking), assume no changes —
        # but say so (error-logging rule): silent "no changes" hid real
        # comparison failures
        Logger.warning(
          "Observatory: cannot compare local/remote for #{branch} " <>
            "(#{inspect(other)}), assuming no changes"
        )

        {:ok, false}
    end
  end

  defp get_git_info(project_root, dirty?) do
    with {sha, 0} <-
           System.cmd("git", ["rev-parse", "HEAD"], cd: project_root, stderr_to_stdout: true),
         {branch, 0} <-
           System.cmd("git", ["rev-parse", "--abbrev-ref", "HEAD"],
             cd: project_root,
             stderr_to_stdout: true
           ),
         {message, 0} <-
           System.cmd("git", ["log", "-1", "--format=%s"],
             cd: project_root,
             stderr_to_stdout: true
           ) do
      branch_name = String.trim(branch)
      branch_name = if dirty?, do: "#{branch_name} (dirty)", else: branch_name

      {:ok,
       %{
         sha: String.trim(sha),
         branch: branch_name,
         message: String.trim(message)
       }}
    else
      {output, code} -> {:error, "git info failed (exit #{code}): #{output}"}
    end
  end

  defp git_has_uncommitted_changes?(project_root) do
    # Exclude untracked files — they are not uncommitted changes and
    # should not mark a deployed branch as dirty.
    case System.cmd("git", ["status", "--porcelain", "--untracked-files=no"],
           cd: project_root,
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        String.trim(output) != ""

      {output, code} ->
        Logger.warning(
          "Observatory: git status failed (exit #{code}): #{String.slice(output, 0, 200)} — " <>
            "assuming clean working tree"
        )

        false
    end
  end

  defp git_pull(project_root, ssh_env) do
    case System.cmd("git", ["pull"], cd: project_root, stderr_to_stdout: true, env: ssh_env) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, "git pull failed (exit #{code}): #{output}"}
    end
  end

  defp run_deps_get(project_root) do
    case System.cmd("mix", ["deps.get"], cd: project_root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, "mix deps.get failed (exit #{code}): #{output}"}
    end
  end

  defp run_compile(project_root) do
    case System.cmd("mix", ["compile"], cd: project_root, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      {output, code} -> {:error, "mix compile failed (exit #{code}): #{output}"}
    end
  end

  defp broadcast_run_created(run_id) do
    Phoenix.PubSub.broadcast(
      AlterneraProxy.PubSub,
      "observatory:runs",
      {:run_created, run_id}
    )
  end

  # Validate git ref names to prevent injection via branch names
  defp valid_git_ref?(ref) do
    Regex.match?(~r/\A[a-zA-Z0-9._\-\/]+\z/, ref)
  end

  # Validate SSH key paths to prevent command injection via GIT_SSH_COMMAND.
  defp valid_ssh_key_path?(path) do
    Regex.match?(~r/\A[a-zA-Z0-9._\-\/]+\z/, path)
  end

  # If GIT_SSH_KEY_PATH is set, valid, and the file exists, use it for git operations.
  # Falls back to default SSH config otherwise.
  defp git_ssh_env do
    case System.get_env("GIT_SSH_KEY_PATH") do
      nil ->
        []

      path ->
        cond do
          not valid_ssh_key_path?(path) ->
            Logger.warning(
              "Observatory: GIT_SSH_KEY_PATH contains invalid characters, using default SSH config"
            )

            []

          not File.exists?(path) ->
            Logger.warning(
              "Observatory: GIT_SSH_KEY_PATH=#{path} does not exist, using default SSH config"
            )

            []

          true ->
            [
              {"GIT_SSH_COMMAND",
               "ssh -i \"#{path}\" -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes"}
            ]
        end
    end
  end

  defp fail_run(run_id, reason) do
    case TestRun.fail_stuck(run_id, %{raw_output: reason},
           actor: AlterneraProxy.SystemActor.new()
         ) do
      {:ok, _} ->
        Logger.info("Observatory PullWorker: marked run #{run_id} as failed")
        TestRun.broadcast_run_completed(run_id)

      {:error, error} ->
        Logger.error(
          "Observatory PullWorker: failed to mark run #{run_id} as failed: #{inspect(error)}"
        )
    end
  end

  defp create_error_notification(reason) do
    # Log at error level - notifications require tenant_id which observatory doesn't have
    Logger.error(
      "Observatory PullWorker FINAL FAILURE (all attempts exhausted): #{inspect(reason)}"
    )
  end
end
