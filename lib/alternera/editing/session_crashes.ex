defmodule Alternera.Editing.SessionCrashes do
  @moduledoc """
  Keeps a session that crashes over and over from being started again and
  again.

  Sessions are `:temporary` (`Editing.SessionSupervisor`), and their
  participants join again as soon as one went down (`Editing.SessionWatch`). A
  draft that loads but crashes its session on a timer (the heartbeat, a
  poll) would then crash, be opened by every participant and crash again for
  as long as anyone has it open. This server monitors every session
  `Editing.Sessions` and `Review.Sessions` start (`track/2`) and records
  each exit other than `:normal` or a shutdown against its key, in an ETS
  table; `Editing.Sessions.open/2` and `Review.Sessions.open/2` refuse a
  key that crashed `limit` times within `window_ms` (default 3 in a
  minute, `:editing_session_crash_limit` as `{limit, window_ms}`) with
  `{:error, :crash_loop}`, logged. Every participant already copes with a
  session it cannot open: the editors edit without one, a review page
  reviews alone, an agent is told. Once the window has passed, the next
  open starts a session again.

  A shutdown (the supervisor or the node stopping) is not a crash of the
  session's own making and is not counted. Crashes older than the window
  are swept every window, so the table holds only recent ones.

  Only a session that started is counted. One whose `init` fails (the
  database down, its document deleted) never gets a pid to track: the open
  returns that error and the participant goes on without a session, and nothing
  opens it again on its own, since participants join again only after a running
  session went down. The open path is not rate-limited for such failures.
  """

  use GenServer

  require Logger

  @table __MODULE__
  @default_limit {3, 60_000}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Watches `pid`, the session of `key`, for crashes. A call, not a cast,
  so the monitor is set before the opener goes on: a session that crashed
  before it would be seen as `:noproc` and not counted.
  """
  @spec track(pid(), term()) :: :ok
  def track(pid, key) when is_pid(pid), do: GenServer.call(__MODULE__, {:track, pid, key})

  @doc """
  Whether the session of `key` crashed too often lately to be started
  again now (logged as an error when it did).
  """
  @spec crash_loop?(term()) :: boolean()
  def crash_loop?(key) do
    {limit, window_ms} = limit()
    since = now_ms() - window_ms
    crashes = Enum.count(:ets.lookup(@table, key), fn {_key, at, _reason} -> at >= since end)

    if crashes >= limit do
      Logger.error(
        "Session #{inspect(key)} crashed #{crashes} times in #{window_ms} ms: not started " <>
          "again until that window has passed"
      )

      true
    else
      false
    end
  end

  @impl true
  def init(_opts) do
    # A duplicate bag: two crashes of a key in the same millisecond, with
    # the same reason, are two rows (a bag would keep one).
    :ets.new(@table, [:named_table, :duplicate_bag, :protected, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:track, pid, key}, _from, monitors) do
    ref = Process.monitor(pid)
    {:reply, :ok, Map.put(monitors, ref, key)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, monitors) do
    {key, monitors} = Map.pop(monitors, ref)

    if key != nil and crash?(reason) do
      {_limit, window_ms} = limit()
      now = now_ms()
      # The key's crashes older than the window go as a new one comes.
      :ets.select_delete(@table, [{{key, :"$1", :_}, [{:<, :"$1", now - window_ms}], [true]}])
      :ets.insert(@table, {key, now, reason})
    end

    {:noreply, monitors}
  end

  # Every window, the crashes older than it go, of every key: a key that
  # crashed once and never again would otherwise keep its row until the
  # node stops.
  def handle_info(:sweep, monitors) do
    {_limit, window_ms} = limit()
    :ets.select_delete(@table, [{{:_, :"$1", :_}, [{:<, :"$1", now_ms() - window_ms}], [true]}])
    schedule_sweep()
    {:noreply, monitors}
  end

  defp schedule_sweep do
    {_limit, window_ms} = limit()
    Process.send_after(self(), :sweep, window_ms)
  end

  # `:noproc`: the session was gone before it was monitored, for a reason
  # nobody knows, so it is not counted.
  defp crash?(:normal), do: false
  defp crash?(:noproc), do: false
  defp crash?(:shutdown), do: false
  defp crash?({:shutdown, _}), do: false
  defp crash?(_reason), do: true

  defp limit, do: Application.get_env(:alternera, :editing_session_crash_limit, @default_limit)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
