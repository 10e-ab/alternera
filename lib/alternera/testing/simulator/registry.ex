defmodule Alternera.Testing.Simulator.Registry do
  @moduledoc """
  The runs that are going, and the trace ids of the requests they sent, as
  the doors look them up.

  Every node of the cluster holds both, in ETS: a call a simulated request
  led to may arrive at any of them, and a door never asks another node. A run
  is put on every node before its first request (`open/2`), and each trace id
  is on every node before its request is sent (`expect/2`); a request whose
  id could not be put everywhere is not sent, since a node that did not know
  it would take the calls it leads to for ordinary traffic.

  A trace id is random and says nothing: only the table ties it to a run. The
  first arrival with it, on the node that sent it, is the sent request
  itself, and gets the secret token its prepared request was stamped with;
  whatever arrives with it later is a call it led to.

  An id is kept for ten minutes after it was made, and a
  run for as long after it ended. Until then a late call is recognised and
  refused; after that it is ordinary traffic, like any other.

  The process owns the tables, sweeps them, reads the tenants' allowed hosts
  again when they change, and ends the runs of a process or node that is
  gone.
  """

  use GenServer

  require Logger

  alias Alternera.NodeRole
  alias Alternera.Proxy.IntrospectionCache
  alias Alternera.Proxy.JwksCache
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.Simulator.Answers
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.Links
  alias Alternera.Testing.Simulator.Portable

  @runs :simulator_runs
  @traces :simulator_traces
  @places :simulator_places
  @sessions :simulator_sessions
  @keep_ms 600_000
  @sweep_ms 30_000
  @cluster_timeout_ms 5_000
  @scope Alternera.Testing.Simulator.Nodes
  @group :registries
  # The load nodes (`Alternera.NodeRole`): they send, and no call arrives there.
  @load_group :load_nodes

  @type head :: %{
          simulation_id: String.t(),
          tenant_id: String.t(),
          environment_id: String.t() | nil,
          started_ms: integer(),
          over_at: integer() | nil,
          owner: node()
        }

  @type arrival :: %{
          run_id: String.t(),
          row: String.t(),
          source: String.t() | nil,
          trace: binary(),
          secret_token: String.t() | nil,
          first?: boolean(),
          head: head()
        }

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc "The `:pg` scope the registries join. It starts before this process."
  def pg_child_spec, do: %{id: @scope, start: {:pg, :start_link, [@scope]}}

  @doc """
  The nodes a run's requests and calls can arrive at: the proxy nodes, this
  one first when it is one. A load node is not among them.
  """
  @spec nodes() :: [node()]
  def nodes, do: if(NodeRole.load?(), do: other_nodes(), else: [node() | other_nodes()])

  @doc "The load nodes of the cluster, by name."
  @spec load_nodes() :: [node()]
  def load_nodes, do: members(@load_group)

  @doc "Every node that takes part in a run: where it arrives and where it is sent from."
  @spec all_nodes() :: [node()]
  def all_nodes, do: Enum.uniq(nodes() ++ load_nodes())

  # Not `Node.list/0`: a shell connected to the cluster serves no traffic.
  defp other_nodes, do: List.delete(members(@group), node())

  defp members(group) do
    @scope |> :pg.get_members(group) |> Enum.map(&node/1) |> Enum.uniq() |> Enum.sort()
  rescue
    # Before the scope is up there is no cluster to speak of.
    ArgumentError -> []
  end

  # -- the run ---------------------------------------------------------------

  @doc """
  Puts a run on every node, ended with `owner` (the calling process). `parts`
  is what the doors read, each by its own name (`part/2`), so a lookup copies
  only what it asks for.
  """
  @spec open(String.t(), %{head: head(), parts: map()}) :: :ok | {:error, String.t()}
  def open(run_id, run) do
    everywhere({:open, run_id, run, self()})
  end

  @doc "Ends a run on every node: from here on every request of it is refused."
  @spec close(String.t()) :: :ok | {:error, String.t()}
  def close(run_id), do: everywhere({:close, run_id})

  @doc "A part of a run, or `default`."
  @spec part(String.t(), term(), term()) :: term()
  def part(run_id, name, default \\ nil) do
    :ets.lookup_element(@runs, {run_id, name}, 2, default)
  rescue
    ArgumentError -> default
  end

  @doc "The ids of the tenant's runs that are going on this node or another."
  @spec active(String.t()) :: [String.t()]
  def active(tenant_id) do
    :ets.select(@runs, [
      {{{:"$1", :head}, %{tenant_id: tenant_id, over_at: nil}}, [], [:"$1"]}
    ])
  rescue
    ArgumentError -> []
  end

  @doc "How many runs that are going belong to `node`."
  @spec owned(node()) :: non_neg_integer()
  def owned(node) do
    :ets.select_count(@runs, [{{{:_, :head}, %{owner: node, over_at: nil}}, [], [true]}])
  rescue
    ArgumentError -> 0
  end

  @doc "Whether a run of the simulation is going, on this node or another."
  @spec going?(String.t()) :: boolean()
  def going?(simulation_id) do
    :ets.select(
      @runs,
      [{{{:_, :head}, %{simulation_id: simulation_id, over_at: nil}}, [], [true]}],
      1
    ) != :"$end_of_table"
  rescue
    ArgumentError -> false
  end

  @doc "The second of the run it is now, on this node's clock."
  @spec second(head()) :: non_neg_integer()
  def second(head), do: max(div(System.system_time(:millisecond) - head.started_ms, 1000), 0)

  @doc "The allowed hosts of a tenant with a run (`Simulator.Hosts`)."
  @spec hosts(String.t()) :: [Hosts.host()]
  def hosts(tenant_id), do: part(:hosts, tenant_id, [])

  # -- the traces ------------------------------------------------------------

  @doc """
  Makes `trace_id` known on every node as one of the run's, sent by `row`.
  `door` is the node the request is sent to, this one unless a load node
  sends it: the first arrival there is the sent request itself, and the
  secret token goes to that node alone. `led_to?` marks a trace no sent
  request is in, only a call made for one (its token's fetch). `source` is
  the kept row of the recorded request the sent one stands for
  (`Simulator.Answers`).
  """
  @spec expect(String.t(), %{
          required(:trace_id) => String.t(),
          required(:row) => String.t(),
          optional(:secret_token) => String.t() | nil,
          optional(:source) => String.t() | nil,
          optional(:led_to?) => boolean(),
          optional(:door) => node()
        }) :: :ok | {:error, String.t()}
  def expect(run_id, %{trace_id: trace_id, row: row} = sent) do
    {:ok, key} = Ecto.UUID.dump(trace_id)
    arrived = if sent[:led_to?], do: 1, else: 0
    source = sent[:source]
    door = sent[:door] || node()
    first = [key, run_id, row, sent[:secret_token], arrived, source]

    with :ok <- expect_at_door(door, first) do
      case List.delete(nodes(), door) do
        [] ->
          :ok

        nodes ->
          nodes
          |> :erpc.multicall(
            __MODULE__,
            :expect_here,
            [key, run_id, row, source],
            @cluster_timeout_ms
          )
          |> all_ok()
      end
    end
  end

  defp expect_at_door(door, first) when door == node(),
    do: apply(__MODULE__, :expect_first, first)

  defp expect_at_door(door, first) do
    :erpc.call(door, __MODULE__, :expect_first, first, @cluster_timeout_ms)
  catch
    kind, reason ->
      Logger.warning(
        "[Simulator.Registry] #{door} did not take a trace: #{inspect({kind, reason})}"
      )

      {:error, "the proxy node #{door} did not take the request's trace id"}
  end

  @doc false
  # The door's side of `expect/2`: the node the sent request arrives at.
  def expect_first(key, run_id, row, secret_token, arrived, source) do
    now = System.monotonic_time(:millisecond)
    :ets.insert(@traces, {key, run_id, row, secret_token, now, arrived, source})
    :ok
  end

  @doc false
  # Another node's side of `expect/2`: never the first arrival, which is the
  # door's.
  def expect_here(key, run_id, row, source \\ nil) do
    :ets.insert(@traces, {key, run_id, row, nil, System.monotonic_time(:millisecond), 1, source})
    :ok
  end

  @doc "The run a request in trace `trace_id` belongs to, or nil. Asked for every request in a trace."
  @spec arrive(String.t()) :: arrival() | nil
  def arrive(trace_id) do
    with {:ok, key} <- Ecto.UUID.dump(trace_id),
         [{^key, run_id, row, token, _at, _seen, source}] <- :ets.lookup(@traces, key),
         %{} = head <- part(run_id, :head) do
      first? = :ets.update_counter(@traces, key, {6, 1}) == 1

      %{
        run_id: run_id,
        row: row,
        source: source,
        trace: key,
        secret_token: if(first?, do: token),
        first?: first?,
        head: head
      }
    else
      _unknown -> nil
    end
  rescue
    # The table is the process's; without it there is no run.
    ArgumentError -> nil
  end

  # -- places in a host's rate -----------------------------------------------

  @doc "Keeps a place in `host`'s rate for the request `ref` (`Simulated.reserve/5`)."
  @spec keep_place(term(), String.t()) :: :ok
  def keep_place(ref, host) do
    :ets.insert(@places, {{ref, host}, System.monotonic_time(:millisecond)})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Whether a place was kept for `ref` at `host`, which it uses up."
  @spec take_place(term(), String.t()) :: boolean()
  def take_place(ref, host) do
    :ets.take(@places, {ref, host}) != []
  rescue
    ArgumentError -> false
  end

  # -- sessions that outlast their request -----------------------------------

  @doc """
  Sends `pid`, a WebSocket's relay on this node, `:simulation_over` when the
  run ends, or at once when it has.
  """
  @spec watch_end(String.t(), pid()) :: :ok
  def watch_end(run_id, pid) do
    :ets.insert(@sessions, {run_id, pid})
    # Asked after the insert: an end in between is seen by one of the two.
    unless match?(%{over_at: nil}, part(run_id, :head)), do: send(pid, :simulation_over)
    :ok
  rescue
    # Without the table there is no run.
    ArgumentError ->
      send(pid, :simulation_over)
      :ok
  end

  @doc "Ends `watch_end/2`: the session is over by itself."
  @spec unwatch_end(String.t(), pid()) :: :ok
  def unwatch_end(run_id, pid) do
    :ets.delete_object(@sessions, {run_id, pid})
    :ok
  rescue
    ArgumentError -> :ok
  end

  # -- the recorder ----------------------------------------------------------

  # A buffer that holds a connection back until the database catches up
  # (`Proxy.RecordingWatermark`) slows the run, so its result says so.
  @buffers [
    :exchange_buffer,
    :connection_buffer,
    :websocket_message_buffer,
    :pipeline_execution_buffer
  ]

  defp watch_recorder do
    :telemetry.detach(__MODULE__)
    events = for buffer <- @buffers, do: [:alternera, buffer, :backpressure]
    :ok = :telemetry.attach_many(__MODULE__, events, &__MODULE__.recorder_held/4, nil)
  end

  @doc false
  def recorder_held([_app, buffer, _event], %{wait_ms: ms}, %{tenant: tenant, shed: false}, _) do
    for run_id <- active(tenant), head = part(run_id, :head) do
      Counts.add(run_id, second(head), :recorder, buffer, [{:held, 1}, {:held_ms, ms}])
    end

    :ok
  end

  def recorder_held(_event, _measurements, _metadata, _config), do: :ok

  # -- the cluster -----------------------------------------------------------

  defp everywhere(message) do
    {replies, missing} =
      GenServer.multi_call(all_nodes(), __MODULE__, message, @cluster_timeout_ms)

    if missing == [] and Enum.all?(replies, &match?({_node, :ok}, &1)),
      do: :ok,
      else: {:error, "these nodes did not answer: #{Enum.map_join(missing, ", ", &to_string/1)}"}
  end

  defp all_ok(results) do
    if Enum.all?(results, &(&1 == {:ok, :ok})),
      do: :ok,
      else: {:error, "a node of the cluster did not take the request's trace id"}
  end

  # -- the process -----------------------------------------------------------

  @impl true
  def init(_opts) do
    :ets.new(@runs, [:named_table, :set, :protected, read_concurrency: true])

    :ets.new(@traces, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@places, [:named_table, :set, :public, write_concurrency: true])
    :ets.new(@sessions, [:named_table, :bag, :public, write_concurrency: true])
    Counts.create_table()
    Answers.create_table()
    Links.create_table()
    :ok = Hosts.subscribe()
    watch_recorder()
    {_ref, _members} = :pg.monitor(@scope, @group)
    :ok = :pg.join(@scope, if(NodeRole.load?(), do: @load_group, else: @group), self())
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, %{owners: %{}}}
  end

  @impl true
  def handle_call({:open, run_id, %{head: head, parts: parts}, owner}, _from, state) do
    # The rules were compiled on the run's node (`Simulator.Portable`).
    parts = if node(owner) == node(), do: parts, else: Portable.revive(parts)
    :ets.insert(@runs, {{:hosts, head.tenant_id}, Hosts.load(head.tenant_id)})
    :ets.insert(@runs, for({name, value} <- parts, do: {{run_id, name}, value}))
    :ets.insert(@runs, {{run_id, :head}, head})
    {:reply, :ok, put_in(state.owners[Process.monitor(owner)], run_id)}
  end

  def handle_call({:close, run_id}, _from, state) do
    end_run(run_id)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {run_id, owners} = Map.pop(state.owners, ref)
    if run_id, do: end_run(run_id)
    {:noreply, %{state | owners: owners}}
  end

  def handle_info({:simulator_hosts_changed, tenant_id}, state) do
    if active(tenant_id) != [],
      do: :ets.insert(@runs, {{:hosts, tenant_id}, Hosts.load(tenant_id)})

    {:noreply, state}
  end

  # A node that is gone took its runs with it (their processes' `:DOWN`).
  # One that joined knows none of the runs that are going, and would take
  # their calls for ordinary traffic: the runs are stopped rather than let
  # reach a real system through it.
  def handle_info({_ref, :join, @group, pids}, state) do
    with [joined | _] <- pids |> Enum.map(&node/1) |> List.delete(node()) do
      for {{run_id, :head}, %{over_at: nil, owner: owner}} when owner == node() <-
            :ets.match_object(@runs, {{:_, :head}, :_}) do
        notify_owner(run_id, {:cluster_changed, joined})
      end
    end

    {:noreply, state}
  end

  def handle_info({_ref, :leave, @group, _pids}, state), do: {:noreply, state}

  def handle_info(:sweep, state) do
    oldest = System.monotonic_time(:millisecond) - @keep_ms

    :ets.select_delete(@traces, [{{:_, :_, :_, :_, :"$1", :_, :_}, [{:<, :"$1", oldest}], [true]}])

    :ets.select_delete(@places, [{{:_, :"$1"}, [{:<, :"$1", oldest}], [true]}])
    Answers.sweep(:_, System.monotonic_time(:millisecond))

    for {{run_id, :head}, %{over_at: at}} when is_integer(at) and at < oldest <-
          :ets.match_object(@runs, {{:_, :head}, :_}) do
      :ets.match_delete(@runs, {{run_id, :_}, :_})
      :ets.delete(@sessions, run_id)
      AuthTokenCache.drop_scope(run_id)
      JwksCache.forget_run(run_id)
      IntrospectionCache.forget_run(run_id)
      Counts.drop(run_id)
      Answers.drop(run_id)
      Links.drop(run_id)
    end

    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.warning("[Simulator.Registry] unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  defp notify_owner(run_id, message) do
    case Elixir.Registry.lookup(Alternera.Testing.Simulator.Names, {:run, run_id}) do
      [{pid, _value}] -> send(pid, message)
      [] -> :ok
    end
  end

  defp end_run(run_id) do
    case :ets.lookup(@runs, {run_id, :head}) do
      [{key, %{over_at: nil} = head}] ->
        :ets.insert(@runs, {key, %{head | over_at: System.monotonic_time(:millisecond)}})
        for {_run_id, pid} <- :ets.take(@sessions, run_id), do: send(pid, :simulation_over)
        :ok

      _over_or_unknown ->
        :ok
    end
  end
end
