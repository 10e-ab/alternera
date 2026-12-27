defmodule Alternera.Testing.Simulator.Sender do
  @moduledoc """
  Sends one share of a run's requests, each at its planned time.

  Every row of the run has a clock of its own: its request number `n` is due
  `n` divided by its rate after the start. A share is every `count`-th of
  them, so shares on different nodes would send the whole between them; a run
  has one share today.

  A due request goes out on a free connection (`Simulator.Connection`), or a
  new one up to `Simulator.Limits.max_connections/0`, whatever the answers to
  earlier requests do. With every connection waiting the next request goes
  late, and its lateness is counted: nothing is skipped to catch up. What was
  not sent when the time is out is counted as not sent. A share whose last
  request goes out early still waits for the time to be out.

  Stopping the process stops its connections with it, and the requests on
  them.
  """

  use GenServer

  require Logger

  alias Alternera.Testing.Simulator.Connection
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Registry, as: Runs

  # A connection gets its request this long before it is due, to run the
  # pipeline that prepares it and to make its trace id known.
  @lead_us 100_000

  def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}}

  @doc """
  Starts sending. The caller gets `{:sent_all, sender}` when the last request
  is out, and `{:drained, sender}` when the last answer is in.
  """
  @spec start_link(%{
          plan: map(),
          share: {non_neg_integer(), pos_integer()},
          token: String.t(),
          owner: pid()
        }) :: GenServer.on_start()
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  @impl true
  def init(%{plan: plan, share: {index, _count} = share, token: token, owner: owner}) do
    Process.flag(:trap_exit, true)
    # Ahead of the clock's zero by the lead, so the first requests are on time.
    start = now() + @lead_us

    state = %{
      run_id: plan.run_id,
      rows: Map.new(plan.rows, &{&1.id, &1}),
      due: Map.new(plan.rows, &{&1.id, index}),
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
        token: token
      }
    }

    {:ok, state, {:continue, :send}}
  end

  @impl true
  def handle_continue(:send, state), do: {:noreply, send_due(state)}

  @impl true
  def handle_info(:due, state), do: {:noreply, send_due(%{state | timer: nil})}

  def handle_info({:idle, pid, target}, state) do
    busy = Map.delete(state.busy, pid)

    {:noreply,
     %{state | busy: busy, idle: [{pid, target} | state.idle]} |> send_due() |> drained()}
  end

  def handle_info({:EXIT, pid, reason}, state) do
    case Map.pop(state.busy, pid) do
      {nil, _busy} ->
        {:noreply, %{state | idle: List.keydelete(state.idle, pid, 0)}}

      # Its request may be out: it has no answer, so it failed.
      {row_id, busy} ->
        Logger.error("[Simulator] a connection of run #{state.run_id} ended: #{inspect(reason)}")
        count(state.run_id, row_id, [{:failed, 1}, {{:problem, "The sender failed."}, 1}])
        {:noreply, %{state | busy: busy} |> send_due() |> drained()}
    end
  end

  # -- the clock -------------------------------------------------------------

  defp send_due(%{sending?: false} = state), do: state

  defp send_due(state) do
    {row_id, at} = next(state)
    now = now()

    cond do
      now >= state.stop_at ->
        sent_all(state)

      # Nothing more is due, but the run lasts its time: what its requests
      # led to still answers by its rules.
      at >= state.stop_at ->
        wait(state, state.stop_at - now)

      at - @lead_us > now ->
        wait(state, at - @lead_us - now)

      true ->
        case connection(state, state.rows[row_id]) do
          {:ok, pid, state} ->
            Connection.send_request(pid, state.rows[row_id], at)
            {_index, count} = state.share

            send_due(%{
              state
              | busy: Map.put(state.busy, pid, row_id),
                due: Map.update!(state.due, row_id, &(&1 + count))
            })

          # The next connection to be free takes it (`{:idle, …}`), unless
          # the time is out first.
          :none_free ->
            wait(state, state.stop_at - now)
        end
    end
  end

  defp next(state) do
    state.due
    |> Enum.map(fn {row_id, number} -> {row_id, planned(state, row_id, number)} end)
    |> Enum.min_by(&elem(&1, 1))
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

  defp count(run_id, row_id, fields) do
    with %{} = head <- Runs.part(run_id, :head),
         do: Counts.add(run_id, Runs.second(head), :sent, row_id, fields)
  end
end
