defmodule AlterneraProxy.PluginHosts.Cluster do
  @moduledoc """
  A plugin host on some nodes of a cluster. A node runs the hosts its own
  configuration lists (`PluginHosts`); no node is named anywhere. Each
  ready member of a pool joins the `:pg` group `{:pool, name}` of its
  kind's scope (`scope/1`), and leaves it when it stops being ready or
  dies, so the group is the cluster's ready members of that host.

  ## The directory

  This process monitors the scope. When a member on another node joins a
  group, it asks that node what the host is (`PluginHosts.shared_entry/2`:
  name, protocol, tenants, written-route rules, reload; never the entry's
  command, paths or credentials) and writes the answer to an ETS table, by
  host name and node; when a node's last member of a host leaves, its row
  goes. A node that does not answer is asked again 2 seconds later. So
  reading what other nodes run (`entry/2`, `names/1`, `nodes/3`) is an ETS
  lookup in the caller, with no call, and the table holds only hosts some
  other node runs now.

  Nodes may describe the same name differently. `entry/2` merges them for
  this node's view: the tenants of all of them (`:all` when any says so),
  the rest from the first node by name. `nodes/3` picks among the nodes
  whose own description allows the tenant and, when asked, has the
  protocol wanted, and the node that runs the call checks its own entry
  again (`PluginHosts.call/5`).

  ## Forwarding

  A node without a pool of a host forwards to one with a ready member,
  with one `:erpc` call (`forward/5`): a step's call, a written document's
  check, the editor's catalogue and Try. Of the nodes `nodes/3` gives it
  tries one at random; a node that cannot be reached or fails the call is
  logged and passed over for the next. A node that does not answer in time
  ends it with `:timeout`, since the call may have run.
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

  @doc "Joins `pid`, a ready member of host `name`, to its group; a no-op without the scope."
  @spec join(atom() | nil, String.t(), pid()) :: :ok
  def join(nil, _name, _pid), do: :ok

  def join(scope, name, pid) do
    if Process.whereis(scope), do: :pg.join(scope, {:pool, name}, pid)
    :ok
  end

  @doc "Takes `pid` out of host `name`'s group."
  @spec leave(atom() | nil, String.t(), pid()) :: :ok
  def leave(nil, _name, _pid), do: :ok

  def leave(scope, name, pid) do
    if Process.whereis(scope), do: :pg.leave(scope, {:pool, name}, pid)
    :ok
  end

  ## Reading the directory

  @doc """
  The other nodes with a ready member of `kind`'s host `name`, in random
  order: those whose own entry lets `tenant_id` call it (any, for nil),
  and, with `accept`, whose entry it accepts.
  """
  @spec nodes(module(), String.t(), String.t() | nil, (map() -> boolean()) | nil) :: [node()]
  def nodes(kind, name, tenant_id \\ nil, accept \\ nil) do
    live = kind |> members(name) |> MapSet.new(&node/1)

    for {node, entry} <- described(kind, name),
        MapSet.member?(live, node),
        tenant_id == nil or allows?(entry, tenant_id),
        accept == nil or accept.(entry) do
      node
    end
    |> Enum.shuffle()
  end

  defp members(kind, name) do
    if Process.whereis(scope(kind)), do: :pg.get_members(scope(kind), {:pool, name}), else: []
  end

  @doc "Whether a node's entry lets `tenant_id` call its host."
  @spec allows?(map(), String.t() | nil) :: boolean()
  def allows?(%{tenants: :all}, _tenant_id), do: true
  def allows?(%{tenants: ids}, tenant_id) when is_list(ids), do: tenant_id in ids
  def allows?(_entry, _tenant_id), do: false

  @doc "The names of `kind`'s hosts another node runs."
  @spec names(module()) :: [String.t()]
  def names(kind) do
    kind |> table() |> :ets.select([{{:"$1", :_}, [], [:"$1"]}]) |> Enum.sort()
  rescue
    ArgumentError -> []
  end

  @doc """
  `kind`'s host `name` as other nodes describe it, merged (see the
  moduledoc), or nil when no other node runs it.
  """
  @spec entry(module(), String.t()) :: map() | nil
  def entry(kind, name) do
    case described(kind, name) do
      [] -> nil
      [{_node, first} | _] = all -> %{first | tenants: tenants(Enum.map(all, &elem(&1, 1)))}
    end
  end

  defp tenants(entries) do
    if Enum.any?(entries, &(&1.tenants == :all)),
      do: :all,
      else: entries |> Enum.flat_map(&List.wrap(&1.tenants)) |> Enum.uniq()
  end

  # Each node's own description, by node name.
  defp described(kind, name) do
    case :ets.lookup(table(kind), name) do
      [{^name, by_node}] -> Enum.sort(by_node)
      [] -> []
    end
  rescue
    ArgumentError -> []
  end

  ## Forwarding

  @doc """
  Runs `AlterneraProxy.PluginHosts.<fun>(args)`, or `module.fun(args)` when
  `fun` is `{module, fun}`, on one of `nodes` (see `nodes/3`), within
  `timeout_ms` plus a hop. `{:ok, result}`; `{:error, :no_ready_host}` when
  there is no node; `{:error, :timeout}` when the node did not answer in
  time; `{:error, :remote_failed}` when every node failed it (each logged).
  """
  @spec forward([node()], String.t(), atom() | {module(), atom()}, list(), non_neg_integer()) ::
          {:ok, term()} | {:error, :no_ready_host | :timeout | :remote_failed}
  def forward(nodes, name, fun, args, timeout_ms) do
    {module, fun} = if is_tuple(fun), do: fun, else: {AlterneraProxy.PluginHosts, fun}
    try_nodes(nodes, name, {module, fun, args}, timeout_ms + @hop_ms, :no_ready_host)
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

    for({{:pool, name}, pids} <- groups, pid <- pids, node(pid) != node(), do: {name, node(pid)})
    |> Enum.uniq()
    |> Enum.each(fn {name, node} -> send(self(), {:describe, name, node}) end)

    {:ok, state}
  end

  @impl true
  def handle_info({ref, :join, {:pool, name}, pids}, %{ref: ref} = state) do
    for node <- Enum.uniq(Enum.map(pids, &node/1)),
        node != node(),
        do: send(self(), {:describe, name, node})

    {:noreply, state}
  end

  def handle_info({ref, :leave, {:pool, name}, pids}, %{ref: ref} = state) do
    left = members(state.kind, name) |> MapSet.new(&node/1)

    for node <- Enum.uniq(Enum.map(pids, &node/1)),
        not MapSet.member?(left, node),
        do: forget(state.kind, name, node)

    {:noreply, state}
  end

  def handle_info({:describe, name, node}, state) do
    # Still a member there: the join may be old by now.
    if Enum.any?(members(state.kind, name), &(node(&1) == node)),
      do: describe(state.kind, name, node)

    {:noreply, state}
  end

  def handle_info(other, state) do
    Logger.debug("Plugin host cluster: ignored #{inspect(other)}")
    {:noreply, state}
  end

  defp describe(kind, name, node) do
    case :erpc.call(
           node,
           AlterneraProxy.PluginHosts,
           :shared_entry,
           [kind, name],
           @entry_timeout_ms
         ) do
      %{} = entry ->
        put(kind, name, node, entry)

      nil ->
        # Its pool is not up yet, or its members are leaving.
        Process.send_after(self(), {:describe, name, node}, @retry_ms)
    end
  catch
    class, reason ->
      Logger.warning(
        "Plugin host #{name}: node #{node} did not say what the host is: " <>
          Exception.format_banner(class, reason)
      )

      Process.send_after(self(), {:describe, name, node}, @retry_ms)
  end

  defp put(kind, name, node, entry) do
    by_node =
      case :ets.lookup(table(kind), name) do
        [{^name, by_node}] -> by_node
        [] -> %{}
      end

    :ets.insert(table(kind), {name, Map.put(by_node, node, entry)})
  end

  defp forget(kind, name, node) do
    case :ets.lookup(table(kind), name) do
      [{^name, by_node}] ->
        by_node = Map.delete(by_node, node)

        if by_node == %{},
          do: :ets.delete(table(kind), name),
          else: :ets.insert(table(kind), {name, by_node})

      [] ->
        true
    end
  end
end
