defmodule Alternera.Testing.Simulator.Sender do
  @moduledoc """
  Sends one share of a run's requests, each at its planned time.

  Every row of the run has a clock of its own: its request number `n` is due
  `n` divided by its rate after the start. A share is every `count`-th of
  them, so the shares send the whole between them. A run has one share, sent
  from its own node, or one for each load node of the cluster
  (`Alternera.NodeRole`), each sent from there to the doors of the run's
  node (`Simulator.Door`).

  A sender runs under its node's `Simulator.Supervisor.senders/0` and
  watches the run's process: it ends when the run does, or when the run's
  node is lost. Every sender of a run starts its clock at the same moment,
  `start_ms` on the wall clock, which the run's node picks a little ahead.

  A run with a recorded window also sends the window's requests, which its
  loader (`Simulator.Loader`) hands over with the times they are due, a
  stretch ahead of the clock. The sender asks for more when it has few left,
  and never sends one the loader has not handed over: when the loader cannot
  keep up, the requests go late, and the run says so.

  A due request goes out on a free connection (`Simulator.Connection`), or a
  new one up to `Simulator.Limits.max_connections/0`, whatever the answers to
  earlier requests do. With every connection waiting the next request goes
  late, and its lateness is counted: nothing is skipped to catch up. What was
  not sent when the time is out is counted as not sent. A share whose last
  request goes out early still waits for the time to be out.

  Stopping the process stops its connections with it, and the requests on
  them.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Testing.Simulator.Connection
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Door
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Links
  alias Alternera.Testing.Simulator.Loader
  alias Alternera.Testing.Simulator.Portable
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.Simulator.Supervisor, as: Processes

  # A connection gets its request this long before it is due, to run the
  # pipeline that prepares it and to make its trace id known.
  @lead_us 100_000
  # With fewer loaded requests than this waiting, the loader is asked for more.
  @low_water 500

  @type arg :: %{
          required(:plan) => map(),
          required(:share) => {non_neg_integer(), pos_integer()},
          required(:token) => String.t(),
          required(:owner) => pid(),
          required(:door) => Door.t(),
          optional(:start_ms) => integer() | nil
        }

  @doc """
  Starts a sender on `node`, under that node's supervisor. `owner`, the run's
  process, gets `{:sent_all, sender}` when the last request is out and
  `{:drained, sender}` when the last answer is in, and watches the sender
  itself.
  """
  @spec start(node(), arg()) :: DynamicSupervisor.on_start_child()
  def start(node, arg) do
    DynamicSupervisor.start_child({Processes.senders(), node}, {__MODULE__, arg})
  catch
    :exit, reason -> {:error, reason}
  end

  @spec start_link(arg()) :: GenServer.on_start()
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(%{door: door} = arg) do
    door = Door.seen_from(door, node())

    # Before anything is sent: a door whose host this node cannot look up
    # would only show as requests that fail to connect.
    case Door.resolve(door) do
      :ok ->
        going(arg, door)

      {:error, reason} ->
        Logger.error(
          "[Simulator] #{node()} cannot find the host #{door.host} of #{door.node}: #{inspect(reason)}"
        )

        {:stop, {:door_not_found, door.host, reason}}
    end
  end

  defp going(%{plan: plan, share: {index, _} = share, token: token, owner: owner} = arg, door) do
    Process.flag(:trap_exit, true)
    Process.monitor(owner)
    # The plan's patterns were compiled on the run's node.
    plan = if node(owner) == node(), do: plan, else: Portable.revive(plan)
    start = clock_zero(arg[:start_ms])

    state = %{
      run_id: plan.run_id,
      rows: Map.new(plan.rows, &{&1.id, &1}),
      due: Map.new(plan.rows, &{&1.id, index}),
      loader: loader(plan, share, start),
      # The pipelines of the rows whose requests the loader hands over.
      compiled: compiled(plan.recorded),
      # The loaded requests, in the order they are due.
      queue: :queue.new(),
      queued: 0,
      asked?: false,
      loaded_all?: false,
      share: share,
      start: start,
      stop_at: start + plan.duration_s * 1_000_000,
      owner: owner,
      idle: [],
      busy: %{},
      timer: nil,
      sending?: true,
      context: %{
        run_id: plan.run_id,
        tenant_id: plan.tenant_id,
        environment_id: plan.environment_id,
        token: token,
        door: door,
        # The sender's zero, and whether requests of the run wait for
        # earlier ones (`Simulator.Links`).
        start: start,
        owner: node(owner)
      }
    }

    {:ok, ask(state), {:continue, :send}}
  end

  # The moment every sender of the run starts at, on this node's clock. Alone,
  # a sender starts ahead of now by the lead, so the first requests are on
  # time.
  defp clock_zero(nil), do: now() + @lead_us

  defp clock_zero(start_ms),
    do: now() + (start_ms - System.system_time(:millisecond)) * 1000

  # Linked: the loader ends with the sender, and the sender fails with it.
  defp loader(%{recorded: nil}, _share, _start), do: nil

  defp loader(plan, share, start) do
    {:ok, pid} = Loader.start_link(%{plan: plan, share: share, sender: self(), start_us: start})
    pid
  end

  defp compiled(nil), do: %{}

  defp compiled(%{rows: rows, rest: rest}),
    do: Map.new([rest | rows], &{&1.id, &1.compiled})

  defp ask(%{loader: nil} = state), do: %{state | loaded_all?: true}

  defp ask(%{asked?: false, loaded_all?: false, queued: queued} = state)
       when queued < @low_water do
    Loader.more(state.loader)
    %{state | asked?: true}
  end

  defp ask(state), do: state

  @impl true
  def handle_continue(:send, state), do: {:noreply, send_due(state)}

  @impl true
  def handle_info(:due, state), do: {:noreply, send_due(%{state | timer: nil})}

  def handle_info({:loaded, loader, items, done?}, %{loader: loader} = state) do
    behind = Enum.count(items, &(state.start + &1.at < now()))

    if behind > 0,
      do: count_run(state.run_id, :loader, :behind, [{:requests, behind}])

    items = for item <- items, do: Map.put(item, :compiled, state.compiled[item.row_id])
    expect(state, items)
    queue = Enum.reduce(items, state.queue, &:queue.in/2)

    state = %{
      state
      | queue: queue,
        queued: state.queued + length(items),
        asked?: false,
        loaded_all?: done?
    }

    {:noreply, state |> ask() |> send_due()}
  end

  def handle_info({:idle, pid, target}, state) do
    busy = Map.delete(state.busy, pid)

    {:noreply,
     %{state | busy: busy, idle: [{pid, target} | state.idle]} |> send_due() |> drained()}
  end

  # The run's process is gone, or its node is: nothing more goes out. Not a
  # `:normal` stop, which would leave the linked connections and the loader
  # running.
  def handle_info({:DOWN, _ref, :process, owner, _reason}, %{owner: owner} = state),
    do: {:stop, {:shutdown, :run_over}, state}

  def handle_info({:EXIT, loader, reason}, %{loader: loader} = state) when is_pid(loader),
    do: {:stop, {:loader, reason}, state}

  def handle_info({:EXIT, pid, reason}, state) do
    case Map.pop(state.busy, pid) do
      {nil, _busy} ->
        {:noreply, %{state | idle: List.keydelete(state.idle, pid, 0)}}

      # Its request may be out: it has no answer, so it failed.
      {{row_id, expected}, busy} ->
        Logger.error("[Simulator] a connection of run #{state.run_id} ended: #{inspect(reason)}")

        count(state.run_id, row_id, [
          {:failed, 1},
          {:failed_of, 1},
          {{:problem, "The sender failed."}, 1}
        ])

        # The requests that recall what it makes must not wait for it.
        unexpect(state, expected)
        {:noreply, %{state | busy: busy} |> send_due() |> drained()}
    end
  end

  # -- the clock -------------------------------------------------------------

  defp send_due(%{sending?: false} = state), do: state

  defp send_due(state) do
    now = now()

    case next(state) do
      _any when now >= state.stop_at ->
        sent_all(state)

      # Nothing is due yet: the loader's next requests wake the sender, and
      # the run lasts its time, since what its requests led to still answers
      # by its rules.
      nil ->
        wait(state, state.stop_at - now)

      {_what, at} when at >= state.stop_at ->
        wait(state, state.stop_at - now)

      {_what, at} when at - @lead_us > now ->
        wait(state, at - @lead_us - now)

      {what, at} ->
        row = row(state, what)

        case connection(state, row) do
          {:ok, pid, state} ->
            Connection.send_request(pid, row, at)

            send_due(%{
              taken(state, what)
              | busy: Map.put(state.busy, pid, {row.id, expected(row)})
            })

          # The next connection to be free takes it (`{:idle, …}`), unless
          # the time is out first.
          :none_free ->
            wait(state, state.stop_at - now)
        end
    end
  end

  # What is due first: a row's next request at its steady rate, or the next
  # loaded one.
  defp next(state) do
    steady =
      for {row_id, number} <- state.due, do: {{:steady, row_id}, planned(state, row_id, number)}

    loaded =
      case :queue.peek(state.queue) do
        {:value, item} -> [{{:loaded, item}, state.start + item.at}]
        :empty -> []
      end

    case steady ++ loaded do
      [] -> nil
      due -> Enum.min_by(due, &elem(&1, 1))
    end
  end

  defp row(state, {:steady, row_id}), do: state.rows[row_id]

  defp row(_state, {:loaded, item}) do
    %{
      id: item.row_id,
      direction: item.direction,
      reauthorize?: false,
      compiled: item.compiled,
      request: item.request,
      source: item.source,
      copy: item.copy
    }
  end

  # The run's node is told which requests whose pipeline runs on the answer
  # are coming, as they are handed over and well before they are due: a
  # later request that recalls what one of them makes waits for it
  # (`Simulator.Links`), whichever node sends it.
  defp expect(state, items) do
    coming =
      for %{compiled: %{answered: %{}}, source: source} = item <- items,
          is_binary(source),
          do: {source, item.copy, item.at}

    owner = node(state.owner)

    cond do
      coming == [] -> :ok
      owner == node() -> Links.expect(state.run_id, coming)
      true -> :erpc.cast(owner, Links, :expect, [state.run_id, coming])
    end
  end

  # What `expect/2` said of a request, for the connection that dies with it.
  defp expected(%{compiled: %{answered: %{}}, source: source, copy: copy}) when is_binary(source),
    do: {source, copy}

  defp expected(_row), do: nil

  defp unexpect(_state, nil), do: :ok

  defp unexpect(state, {source, copy}) do
    owner = node(state.owner)
    args = [state.run_id, copy, source, false]

    if owner == node(),
      do: Links.finish(state.run_id, copy, source, false),
      else: :erpc.cast(owner, Links, :finish, args)

    :ok
  end

  defp taken(state, {:steady, row_id}) do
    {_index, count} = state.share
    %{state | due: Map.update!(state.due, row_id, &(&1 + count))}
  end

  defp taken(state, {:loaded, _item}) do
    ask(%{state | queue: :queue.drop(state.queue), queued: state.queued - 1})
  end

  defp planned(state, row_id, number),
    do: state.start + trunc(number * 1_000_000 / state.rows[row_id].per_second)

  defp wait(state, us) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :due, max(ceil(us / 1000), 1))}
  end

  defp now, do: System.monotonic_time(:microsecond)

  # What is still due before the end was not sent: the run was behind.
  defp sent_all(state) do
    {_index, count} = state.share

    for {row_id, number} <- state.due do
      total = ceil((state.stop_at - state.start) * state.rows[row_id].per_second / 1_000_000)
      left = total |> Kernel.-(number) |> max(0) |> Kernel./(count) |> ceil()

      if left > 0,
        do: count(state.run_id, row_id, [{:not_sent, left}, {{:problem, "Behind."}, left}])
    end

    for {row_id, left} <- state.queue |> :queue.to_list() |> Enum.frequencies_by(& &1.row_id) do
      count(state.run_id, row_id, [{:not_sent, left}, {{:problem, "Behind."}, left}])
    end

    # What the loader had not handed over by the end was never read.
    unless state.loaded_all?, do: count_run(state.run_id, :loader, :behind, [{:unread, 1}])

    if state.timer, do: Process.cancel_timer(state.timer)
    send(state.owner, {:sent_all, self()})
    drained(%{state | sending?: false, timer: nil})
  end

  defp drained(%{sending?: false, busy: busy} = state) when map_size(busy) == 0 do
    send(state.owner, {:drained, self()})
    state
  end

  defp drained(state), do: state

  # -- the connections -------------------------------------------------------

  # One that was last used for the row's own target first: another target
  # needs a new socket.
  defp connection(state, row) do
    target = Connection.target(row)

    cond do
      free = List.keyfind(state.idle, target, 1) -> take(state, free)
      map_size(state.busy) + length(state.idle) < Limits.max_connections() -> open(state)
      state.idle != [] -> take(state, List.last(state.idle))
      true -> :none_free
    end
  end

  defp take(state, {pid, _target} = free),
    do: {:ok, pid, %{state | idle: List.delete(state.idle, free)}}

  defp open(state) do
    {:ok, pid} = Connection.start_link(self(), state.context)
    {:ok, pid, state}
  end

  defp count(run_id, row_id, fields), do: count_run(run_id, :sent, row_id, fields)

  defp count_run(run_id, kind, key, fields) do
    with %{} = head <- Runs.part(run_id, :head),
         do: Counts.add(run_id, Runs.second(head), kind, key, fields)
  end
end
