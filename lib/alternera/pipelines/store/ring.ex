defmodule Alternera.Pipelines.Store.Ring do
  @moduledoc """
  Which node owns a key of a synchronized pipeline store
  (`docs/design/SYNCHRONIZED_STORE_DESIGN.md`).

  Every node that runs the store joins the `:pg` group `:members` of the
  scope `#{inspect(:alternera_store_ring)}` once its writers are up: this
  process starts after them, so a node never owns keys before it can
  answer for them. A node that is connected but still booting is not a
  member, which is why membership comes from `:pg` and not from
  `:net_kernel.monitor_nodes/1`.

  The process monitors the scope and keeps an `ExHashRing.Ring` of the
  members' nodes. `owner/1` reads that ring's ETS table in the caller, with
  no call. Every node computes the same owner for a key from the same
  members; a member that joins or leaves moves only its share of the keys,
  and those start empty at their new owner (nothing is handed over).
  Without distribution, or before this process runs, every key is this
  node's.

  `mark_unreachable/1` records an owner a call could not reach. For
  #{2_000} ms after that, `reachable?/1` says no, so calls fail (or fall
  back) at once instead of each waiting out a timeout, and the sweeper
  keeps the rows a `:local` fallback wrote for its keys.

  A load node (`Alternera.NodeRole`) monitors the scope and does not join:
  it computes the same owners as the members and owns no key itself, so no
  key moves when it comes or goes.

  It also listens on `Store.Limits.invalidate_topic/0`, so a change to a
  store's settings on another node drops this node's cached copy.
  """

  use GenServer

  require Logger

  alias Alternera.Pipelines.Store.Limits

  @scope :alternera_store_ring
  @group :members
  @hash_ring :alternera_store_hash_ring
  @unreachable :alternera_store_unreachable
  @unreachable_ms 2_000
  @fallback_keep_ms 60_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The `:pg` scope. It starts before this process (`Pipelines.ProxyHook`)."
  def pg_child_spec, do: %{id: @scope, start: {:pg, :start_link, [@scope]}}

  @doc """
  The node that owns the key `{tenant, store name, stored key}`, all three
  text, hashed together. This node when there is no ring yet.
  """
  @spec owner({String.t(), String.t(), String.t()}) :: node()
  def owner({tenant, name, key})
      when is_binary(tenant) and is_binary(name) and is_binary(key) do
    case find_node(ring_key(tenant, name, key)) do
      {:ok, owner} -> owner_node(owner)
      {:error, _no_ring_or_empty} -> node()
    end
  end

  # Only the lookup is rescued: its table is not there yet before this
  # process started.
  defp find_node(hashed) do
    ExHashRing.Ring.find_node(@hash_ring, hashed)
  rescue
    ArgumentError -> {:error, :no_ring}
  end

  # A member joined through `:pg`, so this VM has connected to it and its
  # name is an atom already. Should the ring ever hold a name this VM has
  # not seen, the key is kept here, which routes it differently from the
  # other nodes: say so rather than doing it silently.
  defp owner_node(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError ->
      Logger.error(
        "Pipeline store: the ring names #{name} as a key's owner, a node this one " <>
          "has never seen; keeping the key on this node"
      )

      node()
  end

  @doc "The member nodes, this one included."
  @spec members() :: [node()]
  def members do
    case Process.whereis(@scope) do
      nil -> [node()]
      _scope -> member_nodes()
    end
  end

  @doc "Records that a call to `owner` failed."
  @spec mark_unreachable(node()) :: :ok
  def mark_unreachable(owner) do
    if :ets.whereis(@unreachable) != :undefined,
      do: :ets.insert(@unreachable, {owner, System.monotonic_time(:millisecond)})

    :ok
  end

  @doc "False for #{@unreachable_ms} ms after a call to `owner` failed."
  @spec reachable?(node()) :: boolean()
  def reachable?(owner), do: not failed_within?(owner, @unreachable_ms)

  @doc """
  Whether rows a `:local` fallback wrote for `owner`'s keys should be kept:
  true while the owner failed within the last #{@fallback_keep_ms} ms.
  """
  @spec keep_fallback?(node()) :: boolean()
  def keep_fallback?(owner), do: failed_within?(owner, @fallback_keep_ms)

  defp failed_within?(owner, ms) do
    with tid when tid != :undefined <- :ets.whereis(@unreachable),
         [{^owner, at}] <- :ets.lookup(@unreachable, owner) do
      System.monotonic_time(:millisecond) - at < ms
    else
      _never -> false
    end
  end

  # A tenant, a store name and a key, apart by NUL bytes.
  defp ring_key(tenant, name, key), do: IO.iodata_to_binary([tenant, 0, name, 0, key])

  # -- server -----------------------------------------------------------------

  @impl true
  def init(_opts) do
    if :ets.whereis(@unreachable) == :undefined,
      do: :ets.new(@unreachable, [:set, :public, :named_table, write_concurrency: true])

    {:ok, _ring} =
      ExHashRing.Ring.start_link(name: @hash_ring, nodes: [Atom.to_string(node())])

    {ref, _groups} = :pg.monitor_scope(@scope)
    # A load node owns no key: it watches the members, so that its sender's
    # pipelines reach a synchronized store's owner, and no key moves when it
    # comes or goes (`Alternera.NodeRole`).
    if not Alternera.NodeRole.load?(), do: :ok = :pg.join(@scope, @group, self())
    Phoenix.PubSub.subscribe(Alternera.PubSub, Limits.invalidate_topic())

    state = %{pg_ref: ref, nodes: []}
    {:ok, update_ring(state)}
  end

  @impl true
  def handle_info({ref, _join_or_leave, @group, _pids}, %{pg_ref: ref} = state),
    do: {:noreply, update_ring(state)}

  def handle_info({ref, _join_or_leave, _other_group, _pids}, %{pg_ref: ref} = state),
    do: {:noreply, state}

  # A change made here dropped this node's copy already
  # (`Limits.broadcast_invalidate/1`).
  def handle_info({:store_configs_changed, _tenant_id, origin}, state) when origin == node(),
    do: {:noreply, state}

  def handle_info({:store_configs_changed, tenant_id, _origin}, state) do
    Limits.invalidate(tenant_id)
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp update_ring(state) do
    nodes = member_nodes()

    if nodes != state.nodes do
      {:ok, _generation} =
        ExHashRing.Ring.set_nodes(@hash_ring, Enum.map(nodes, &Atom.to_string/1))

      Logger.info("Pipeline store: synchronized store owners are now #{inspect(nodes)}")
    end

    %{state | nodes: nodes}
  end

  defp member_nodes do
    @scope
    |> :pg.get_members(@group)
    |> Enum.map(&node/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> case do
      [] -> [node()]
      nodes -> nodes
    end
  end
end
