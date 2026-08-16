defmodule ReactiveProxy.Observatory.RestartWorker do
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

  alias ReactiveProxy.Observatory.TestWorker

  @load_config_keys ~w(protocols payloads warmup scenarios multiplier)

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run_id = Map.fetch!(args, "run_id")
    test_type = Map.fetch!(args, "test_type")

    # Step 1: Enqueue TestWorker scheduled 60 seconds in the future BEFORE halt
    # Forward all load config keys so they aren't lost across the restart
    Logger.info("Observatory RestartWorker: enqueuing TestWorker for run #{run_id}")

    worker_args =
      args
      |> Map.take(@load_config_keys)
      |> Map.merge(%{"run_id" => run_id, "test_type" => test_type})

    # Pinned to this instance's queue: the code under test was pulled and
    # compiled on THIS filesystem, and it is this instance the halt below
    # reboots. `InstanceIdentity.id/0` is stable across restarts, so the
    # rebooted instance polls the same queue and picks the job up.
    case worker_args
         |> TestWorker.new(schedule_in: 60, queue: ReactiveProxy.Observatory.instance_queue())
         |> Oban.insert() do
      {:ok, _job} ->
        # Step 2: Notify connected clients, then halt BEAM with exit code 120.
        # The start script and Docker restart policy detect this code and restart.
        Logger.info("Observatory RestartWorker: broadcasting restart notice, halting in 500ms")

        Phoenix.PubSub.broadcast(
          ReactiveProxy.PubSub,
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
end
