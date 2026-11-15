defmodule AlterneraProxy.PluginHosts.Cluster do
  @moduledoc """
  A plugin host on some nodes of a cluster. A node runs the hosts its own
  configuration lists (`PluginHosts`); no node is named anywhere. A host
  is known by its key, `{tenant_id, name}` (`PluginHosts.key/2`): host
  names are per tenant, so two tenants' hosts of one name are two hosts.
  Three `:pg` groups of its kind's scope (`scope/1`) say where a host is:

    * `{:host, key}`: the pool's manager joins it for as long as the pool
      lives (`announce/3`), so the group is the nodes that configure the
      host, whether a member runs there or not (`min: 0`);
    * `{:pool, key}`: each ready member joins it, and leaves when it stops
      being ready or dies, so the group is the cluster's ready members;
    * `{:outage, key}`: the manager joins it while no member of its pool
      can serve and none is on its way (`outage/4`).

  ## The directory

  This process monitors the scope. When a manager on another node joins
  `{:host, key}`, it asks that node what the host is
  (`PluginHosts.shared_entry/2`: name, protocol, tenant, written-route
  rules, reload; never the entry's command, paths or credentials) and
  writes the answer to an ETS table, by key and node; when it leaves (its
  pool stopped), the row goes. A node that does not answer is asked again
  2 seconds later. So reading what other nodes configure (`entry/2`,
  `keys/1`, `nodes/3`) is an ETS lookup in the caller, with no call, and
  the table holds only hosts some other node configures now.

  Nodes may still describe one host differently (two configurations out
  of step during a rollout): `entry/2` is the first node's by node name,
  and `nodes/3` picks, when asked, among those whose description has the
  protocol wanted.

  ## Forwarding

  A node without a pool of a host forwards to one that configures it, with
  one `:erpc` call (`forward/5`): a step's call, a written document's
  check, the editor's catalogue and Try. `nodes/3` gives the nodes with a
  ready member first, in random order; then those that run none, in an
  order that is the same on every node for a host (by a hash of host and
  node), so that while no node has a member ready the calls of the whole
  cluster start one on one node, not one on each; then the nodes in an
  outage, in random order. It tries them in that order, so a node that
  must start a member is asked only when no node has one ready, and a node
  in an outage only when no other can take the call. A node that cannot be
  reached or fails the call is logged and passed over for the next. A node
  that does not answer in time ends it with `:timeout`, since the call may
  have run. The receiving node waits for its start within the call's own
  deadline, as for a call of its own, so the forward allows that deadline
  plus a hop: a start slower than the deadline is that node's refusal
  (`:no_ready_host`, `:not_ready`), not a `:timeout` here.
  """

  use GenServer

  require Logger

  @retry_ms 2_000
  @entry_timeout_ms 1_000
  # What a forwarded call may take beyond its own deadline: the hop there
  # and back.
  @hop_ms 1_000

  @doc "The `:pg` scope `kind`'s ready members join."
  @spec scope(module()) :: atom()
  def scope(kind), do: Module.concat(kind, HostScope)

  @doc "The `:pg` scope's child spec."
  def pg_child_spec(kind),
    do: %{id: {:pg, kind}, start: {:pg, :start_link, [scope(kind)]}}

  def child_spec(kind),
    do: %{id: {__MODULE__, kind}, start: {__MODULE__, :start_link, [kind]}}

  def start_link(kind),
    do: GenServer.start_link(__MODULE__, kind, name: Module.concat(kind, HostCluster))

  defp table(kind), do: Module.concat(kind, HostClusterEntries)

  ## Members

  @doc """
  Joins `pid`, the manager of a pool of host `key`, to `{:host, key}`:
  this node configures the host. It leaves the group when it dies. A no-op
  without the scope.
  """
  @spec announce(atom() | nil, term(), pid()) :: :ok
  def announce(nil, _key, _pid), do: :ok

  def announce(scope, key, pid) do
    if Process.whereis(scope), do: :pg.join(scope, {:host, key}, pid)
    :ok
  end

  @doc """
  Puts `pid`, the manager of a pool of host `key`, in `{:outage, key}`
  (`true`) or takes it out (`false`). A no-op without the scope.
  """
  @spec outage(atom() | nil, term(), pid(), boolean()) :: :ok
  def outage(nil, _key, _pid, _outage), do: :ok

  def outage(scope, key, pid, outage) do
    cond do
      Process.whereis(scope) == nil -> :ok
      outage -> :pg.join(scope, {:outage, key}, pid)
      true -> :pg.leave(scope, {:outage, key}, pid)
    end

    :ok
  end

  @doc "Joins `pid`, a ready member of host `key`, to its group; a no-op without the scope."
  @spec join(atom() | nil, term(), pid()) :: :ok
  def join(nil, _key, _pid), do: :ok

  def join(scope, key, pid) do
    if Process.whereis(scope), do: :pg.join(scope, {:pool, key}, pid)
    :ok
  end

  @doc "Takes `pid` out of host `key`'s group."
  @spec leave(atom() | nil, term(), pid()) :: :ok
  def leave(nil, _key, _pid), do: :ok

  def leave(scope, key, pid) do
    if Process.whereis(scope), do: :pg.leave(scope, {:pool, key}, pid)
    :ok
  end

  ## Reading the directory

  @doc """
  The other nodes that configure `kind`'s host `key`, those whose entry
  `accept` accepts when given. The nodes with a ready member come first,
  in random order; then those that run none (they start one when called),
  in an order by host and node that every node shares; then those in an
  outage, in random order (see the moduledoc).
  """
  @spec nodes(module(), term(), (map() -> boolean()) | nil) :: [node()]
  def nodes(kind, key, accept \\ nil) do
    configuring = kind |> members({:host, key}) |> MapSet.new(&node/1)
    ready = kind |> members({:pool, key}) |> MapSet.new(&node/1)
    outage = kind |> members({:outage, key}) |> MapSet.new(&node/1)

    by_tier =
      for {node, entry} <- described(kind, key),
          MapSet.member?(configuring, node),
          accept == nil or accept.(entry) do
        node
      end
      |> Enum.group_by(fn node ->
        cond do
          MapSet.member?(ready, node) -> :ready
          MapSet.member?(outage, node) -> :outage
          true -> :cold
        end
      end)

    Enum.shuffle(Map.get(by_tier, :ready, [])) ++
      Enum.sort_by(Map.get(by_tier, :cold, []), &:erlang.phash2({key, &1})) ++
      Enum.shuffle(Map.get(by_tier, :outage, []))
  end

  defp members(kind, group) do
    if Process.whereis(scope(kind)), do: :pg.get_members(scope(kind), group), else: []
  end

  @doc "The keys, `{tenant_id, name}`, of `kind`'s hosts another node configures."
  @spec keys(module()) :: [{String.t(), String.t()}]
  def keys(kind) do
    kind |> table() |> :ets.select([{{:"$1", :_}, [], [:"$1"]}]) |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  @doc """
  `kind`'s host `key` as the first other node by name describes it, or nil
  when no other node configures it.
  """
  @spec entry(module(), term()) :: map() | nil
  def entry(kind, key) do
    case described(kind, key) do
      [] -> nil
      [{_node, first} | _] -> first
    end
  end

  # Each node's own description, by node name.
  defp described(kind, key) do
    case :ets.lookup(table(kind), key) do
      [{^key, by_node}] -> Enum.sort(by_node)
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  ## Forwarding

  @doc """
  Runs `AlterneraProxy.PluginHosts.<fun>(args)`, or `module.fun(args)` when
  `fun` is `{module, fun}`, on one of `nodes` (see `nodes/3`; `label`
  names the host in the log), within
  `timeout_ms` plus a hop. `{:ok, result}`; `{:error, :no_ready_host}` when
  there is no node; `{:error, :timeout}` when the node did not answer in
  time; `{:error, :remote_failed}` when every node failed it (each logged).
  """
  @spec forward([node()], String.t(), atom() | {module(), atom()}, list(), non_neg_integer()) ::
          {:ok, term()} | {:error, :no_ready_host | :timeout | :remote_failed}
  def forward(nodes, label, fun, args, timeout_ms) do
    {module, fun} = if is_tuple(fun), do: fun, else: {AlterneraProxy.PluginHosts, fun}
    try_nodes(nodes, label, {module, fun, args}, timeout_ms + @hop_ms, :no_ready_host)
  end

  defp try_nodes([], _name, _mfa, _timeout, last), do: {:error, last}

  defp try_nodes([node | rest], name, {module, fun, args} = mfa, timeout, _last) do
    {:ok, :erpc.call(node, module, fun, args, timeout)}
  catch
    :error, {:erpc, :noconnection} ->
      Logger.warning("Plugin host #{name}: node #{node} is not reachable; trying another")
      try_nodes(rest, name, mfa, timeout, :no_ready_host)

    :error, {:erpc, :timeout} ->
      Logger.warning("Plugin host #{name}: node #{node} did not answer #{fun} in time")
      {:error, :timeout}

    class, reason ->
      Logger.error(
        "Plugin host #{name}: #{inspect(module)}.#{fun} forwarded to #{node} failed: " <>
          Exception.format(class, reason)
      )

      try_nodes(rest, name, mfa, timeout, :remote_failed)
  end

  ## The process

  @impl true
  def init(kind) do
    :ets.new(table(kind), [:named_table, :protected, :set, read_concurrency: true])
    {ref, groups} = :pg.monitor_scope(scope(kind))
    state = %{kind: kind, ref: ref}

    for({{:host, key}, pids} <- groups, pid <- pids, node(pid) != node(), do: {key, node(pid)})
    |> Enum.uniq()
    |> Enum.each(fn {key, node} -> send(self(), {:describe, key, node}) end)

    {:ok, state}
  end

  @impl true
  def handle_info({ref, :join, {:host, key}, pids}, %{ref: ref} = state) do
    for node <- Enum.uniq(Enum.map(pids, &node/1)),
        node != node(),
        do: send(self(), {:describe, key, node})

    {:noreply, state}
  end

  def handle_info({ref, :leave, {:host, key}, pids}, %{ref: ref} = state) do
    left = members(state.kind, {:host, key}) |> MapSet.new(&node/1)

    for node <- Enum.uniq(Enum.map(pids, &node/1)),
        not MapSet.member?(left, node),
        do: forget(state.kind, key, node)

    {:noreply, state}
  end

  # Ready members and outages come and go; `nodes/3` reads those groups
  # when asked.
  def handle_info({ref, _join_or_leave, {tag, _key}, _pids}, %{ref: ref} = state)
      when tag in [:pool, :outage],
      do: {:noreply, state}

  def handle_info({:describe, key, node}, state) do
    # Still configured there: the join may be old by now.
    if Enum.any?(members(state.kind, {:host, key}), &(node(&1) == node)),
      do: describe(state.kind, key, node)

    {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.debug("Plugin host cluster: ignored #{inspect(other)}")
    {:noreply, state}
  end

  defp describe(kind, key, node) do
    case :erpc.call(
           node,
           AlterneraProxy.PluginHosts,
           :shared_entry,
           [kind, key],
           @entry_timeout_ms
         ) do
      %{} = entry ->
        put(kind, key, node, entry)

      nil ->
        # Its pool is not registered yet, or is stopping.
        Process.send_after(self(), {:describe, key, node}, @retry_ms)
    end
  catch
    class, reason ->
      Logger.warning(
        "Plugin host #{label(key)}: node #{node} did not say what the host is: " <>
          Exception.format_banner(class, reason)
      )

      Process.send_after(self(), {:describe, key, node}, @retry_ms)
  end

  defp label({tenant_id, name}), do: "#{name} of tenant #{tenant_id}"
  defp label(key), do: inspect(key)

  defp put(kind, key, node, entry) do
    by_node =
      case :ets.lookup(table(kind), key) do
        [{^key, by_node}] -> by_node
        [] -> %{}
      end

    :ets.insert(table(kind), {key, Map.put(by_node, node, entry)})
  end

  defp forget(kind, key, node) do
    case :ets.lookup(table(kind), key) do
      [{^key, by_node}] ->
        by_node = Map.delete(by_node, node)

        if by_node == %{},
          do: :ets.delete(table(kind), key),
          else: :ets.insert(table(kind), {key, by_node})

      [] ->
        true
    end
  end
end
