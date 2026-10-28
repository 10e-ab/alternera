defmodule AlterneraProxy.Observatory.RestartWorker do
  @moduledoc """
  Oban worker that enqueues TestWorker, then halts the BEAM to trigger a container restart.

  The key insight: enqueue TestWorker BEFORE halting. The halt kills the BEAM,
  but since the job is already in Postgres, it will execute when the container restarts.

  Requires `restart: unless-stopped` on the Docker Compose app service so that
  Docker automatically restarts the container after the BEAM exits.
  """

  use Oban.Worker,
    queue: :observatory,
    max_attempts: 1

  require Logger

  alias AlterneraProxy.Observatory.TestWorker

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run_id = Map.fetch!(args, "run_id")

    # Step 1: Enqueue TestWorker scheduled 60 seconds in the future BEFORE halt
    Logger.info("Observatory RestartWorker: enqueuing TestWorker for run #{run_id}")

    case args |> test_worker_job() |> Oban.insert() do
      {:ok, _job} ->
        # Step 2: Notify connected clients, then halt BEAM with exit code 120.
        # The start script and Docker restart policy detect this code and restart.
        Logger.info("Observatory RestartWorker: broadcasting restart notice, halting in 500ms")

        Phoenix.PubSub.broadcast(
          AlterneraProxy.PubSub,
          "system",
          {:server_restarting, :observatory_update}
        )

        # Brief window for broadcast to propagate to connected LiveViews
        Process.sleep(500)
        System.halt(120)

      {:error, error} ->
        Logger.error(
          "Observatory RestartWorker: failed to enqueue TestWorker for run #{run_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  The `TestWorker` job this restart hands the run to, built from this
  worker's own args.

  Forwards EVERY run-configuration key (`Observatory.run_config_keys/0`),
  not just the load-test ones: the VM restart is the only hop in the chain
  with no in-memory state, so anything not written into this job — the
  conformance suite, a system-test file subset, case filters — is gone, and
  `TestWorker` silently runs its defaults in place of what was scheduled.

  Pinned to this instance's queue: the code under test was pulled and
  compiled on THIS filesystem, and it is this instance the halt reboots.
  `InstanceIdentity.id/0` is stable across restarts, so the rebooted
  instance polls the same queue and picks the job up.

  Public (rather than folded into `perform/1`) because `perform/1` halts
  the BEAM: this is the seam tests inspect.
  """
  def test_worker_job(args) do
    run_id = Map.fetch!(args, "run_id")
    test_type = Map.fetch!(args, "test_type")

    args
    |> Map.take(AlterneraProxy.Observatory.run_config_keys())
    |> Map.merge(%{"run_id" => run_id, "test_type" => test_type})
    |> TestWorker.new(schedule_in: 60, queue: AlterneraProxy.Observatory.instance_queue())
  end
end
