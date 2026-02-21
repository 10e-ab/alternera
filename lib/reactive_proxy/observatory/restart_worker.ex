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

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    run_id = Map.fetch!(args, "run_id")
    test_type = Map.fetch!(args, "test_type")

    # Step 1: Enqueue TestWorker scheduled 60 seconds in the future BEFORE halt
    Logger.info("Observatory RestartWorker: enqueuing TestWorker for run #{run_id}")

    case %{"run_id" => run_id, "test_type" => test_type}
         |> TestWorker.new(scheduled_in: 60)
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
