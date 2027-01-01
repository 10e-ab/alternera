defmodule Alternera.Proxy.DatabaseHealth.JobPause do
  @moduledoc """
  Holds this node's background jobs while the database is declared offline.

  A database that is declared offline may still answer. Oban would then go on
  handing out jobs, each of which fails for want of the database and loses one
  of its attempts, until none is left. So the node's queues are paused, and
  those it paused go on when the declaration ends. In an outage that is not
  declared nothing is handed out anyway.

  Pausing goes by way of the database, which may be stopped at any moment, so
  the queues are looked at again every ten seconds.
  """

  use GenServer

  require Logger

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Declaration

  @interval_ms 10_000

  @doc """
  Options, for tests: `:queues` answers the running queues as
  `%{queue: name, paused: boolean}`, `:pause` and `:resume` take a name.
  """
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name(Keyword.get(opts, :name, __MODULE__)))

  defp name(nil), do: []
  defp name(name), do: [name: name]

  @impl true
  def init(opts) do
    :ok = DatabaseHealth.subscribe_local()

    state = %{
      queues: Keyword.get(opts, :queues, &Oban.check_all_queues/0),
      pause: Keyword.get(opts, :pause, &Oban.pause_queue(queue: &1, local_only: true)),
      resume: Keyword.get(opts, :resume, &Oban.resume_queue(queue: &1, local_only: true)),
      held: MapSet.new()
    }

    {:ok, state, {:continue, :look}}
  end

  @impl true
  def handle_continue(:look, state), do: {:noreply, look(state)}

  @impl true
  def handle_info({:database_health, _status}, state), do: {:noreply, look(state)}
  def handle_info(:look, state), do: {:noreply, look(state)}

  def handle_info(message, state) do
    Logger.warning("[JobPause] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  defp look(state) do
    declared? = Declaration.current() != nil

    if declared? or MapSet.size(state.held) > 0 do
      Process.send_after(self(), :look, @interval_ms)
      follow(state, declared?)
    else
      state
    end
  end

  defp follow(state, declared?) do
    queues = state.queues.()
    running = for %{queue: queue, paused: false} <- queues, do: queue
    paused = for %{queue: queue, paused: true} <- queues, do: queue

    if declared? do
      Enum.each(running, &tell(state.pause, &1, "pause"))
      %{state | held: MapSet.union(state.held, MapSet.new(running))}
    else
      held = MapSet.intersection(state.held, MapSet.new(paused))
      Enum.each(held, &tell(state.resume, &1, "resume"))
      # Seen running at the next look, and then forgotten.
      %{state | held: held}
    end
  end

  # Tried again at the next look.
  defp tell(call, queue, what) do
    with {:error, reason} <- call.(queue),
         do: Logger.error("[JobPause] could not #{what} the queue #{queue}: #{inspect(reason)}")
  rescue
    error ->
      Logger.error("[JobPause] could not #{what} the queue #{queue}: #{Exception.message(error)}")
  end
end
