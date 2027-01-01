defmodule Alternera.Proxy.DatabaseHealth.Declaration do
  @moduledoc """
  The database declared offline by an administrator, for planned maintenance:
  `DatabaseHealth` then says `:offline` whatever the database answers, until
  somebody ends it.

  It holds on every node. The latest decision counts, by its time: it is sent
  to the others as it is made, and to a node that joins. Each node keeps it in
  a file, since it has to outlive a restart while the database is stopped. That
  it was ended is kept too: a node that was down meanwhile still has the
  declaration in its own file. Turning the offline mode off ends it.
  """

  use GenServer

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.SealedTerm

  @topic "proxy:database_declaration"
  @key {__MODULE__, :decision}
  @what "that the database is declared offline"

  @type t :: %{offline?: boolean(), by: String.t(), at: DateTime.t()}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Who declared the database offline and when, or nil."
  @spec current() :: t() | nil
  def current do
    case :persistent_term.get(@key, nil) do
      %{offline?: true} = decision -> decision
      _none -> nil
    end
  end

  @doc "Declares the database offline, in the name of `by`. In effect on this node when it answers."
  @spec declare(String.t()) :: :ok | {:error, :mode_off}
  def declare(by) when is_binary(by) do
    if DatabaseOfflineMode.enabled?(), do: decide(true, by), else: {:error, :mode_off}
  end

  @doc "Ends it: the health check decides again."
  @spec withdraw(String.t()) :: :ok
  def withdraw(by) when is_binary(by), do: decide(false, by)

  defp decide(offline?, by) do
    GenServer.call(
      __MODULE__,
      {:decide, %{offline?: offline?, by: by, at: DateTime.utc_now()}},
      15_000
    )
  end

  # -- server ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, @topic)
    :ok = DatabaseOfflineMode.subscribe_local()
    :ok = :net_kernel.monitor_nodes(true)
    path = SealedTerm.path(InstanceIdentity.id(), "declared")

    # A decision this node has outlives a crash of this process.
    with nil <- :persistent_term.get(@key, nil),
         %{} = decision <- SealedTerm.read(path, @what),
         do: :persistent_term.put(@key, decision)

    broadcast({:tell_me, node()})
    {:ok, %{path: path, mode?: DatabaseOfflineMode.enabled?()}}
  end

  @impl true
  def handle_call({:decide, decision}, _from, state) do
    take(decision, state)
    broadcast({:decided, node(), SealedTerm.seal(decision)})
    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:database_offline_mode, %{enabled: enabled?}}, state) do
    if state.mode? and not enabled?, do: mode_off(state)
    {:noreply, %{state | mode?: enabled?}}
  end

  def handle_info(message, state) when elem(message, 1) == node(), do: {:noreply, state}

  def handle_info({:decided, origin, sealed}, state) do
    case SealedTerm.unseal(sealed) do
      {:ok, decision} ->
        if later?(decision), do: take(decision, state)

      {:error, reason} ->
        Logger.error(
          "[DatabaseHealth] could not read what #{origin} decided: #{inspect(reason)}. " <>
            "Do both nodes have the same CLOAK_KEY?"
        )
    end

    {:noreply, state}
  end

  def handle_info({:tell_me, _origin}, state), do: {:noreply, tell(state)}
  def handle_info({:nodeup, _node}, state), do: {:noreply, tell(state)}
  def handle_info({:nodedown, _node}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.warning("[DatabaseHealth] unexpected message ignored: #{inspect(message, limit: 5)}")
    {:noreply, state}
  end

  defp later?(%{at: at}) do
    case :persistent_term.get(@key, nil) do
      nil -> true
      decision -> DateTime.after?(at, decision.at)
    end
  end

  defp take(decision, state) do
    :persistent_term.put(@key, decision)
    SealedTerm.save(state.path, decision, @what)

    if decision.offline?,
      do: Logger.warning("[DatabaseHealth] #{decision.by} declared the database offline"),
      else: Logger.warning("[DatabaseHealth] #{decision.by} ended the declared outage")

    DatabaseHealth.follow_declaration()
  end

  # Dated just after the declaration it ends, so that no later one is undone by
  # a node that hears of the mode late.
  defp mode_off(state) do
    if declared = current() do
      at = DateTime.add(declared.at, 1, :microsecond)
      take(%{offline?: false, by: "turning Database offline mode off", at: at}, state)
    end
  end

  defp tell(state) do
    if decision = :persistent_term.get(@key, nil),
      do: broadcast({:decided, node(), SealedTerm.seal(decision)})

    state
  end

  defp broadcast(message) do
    with {:error, reason} <- Phoenix.PubSub.broadcast(Alternera.PubSub, @topic, message),
         do: Logger.error("[DatabaseHealth] could not tell the other nodes: #{inspect(reason)}")
  end
end
