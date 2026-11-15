defmodule AlterneraProxy.PluginHosts.Starter do
  @moduledoc """
  Starts one kind's configured hosts (`PluginHosts.configured/1`), each
  once its `tenant` slug names a tenant (`Plugin.Host.tenant_id_for_slug/1`):
  the pool (`PluginHosts.pool_child/3`) runs under the kind's
  `DynamicSupervisor` of pools (`pools/1`) and carries the tenant's id.

  Each lookup runs in a process of its own, monitored, so a slow database
  holds up neither this process nor the other entries. An entry whose
  slug is not looked up is asked again after 1 second, the wait doubling
  to at most 30. A plugin package starts before the proxy's database, so
  at boot the answer is usually `:not_started`, logged at debug: no error.
  No such tenant is logged as a warning and a disabled tenant at info,
  each once until the answer changes, and asked again on the same
  schedule, so a tenant created, given the slug or enabled later brings
  its host up. Any other failure (the read failed, the lookup crashed) is
  logged as a warning on every attempt.

  The slug is looked up once: a host keeps the tenant it started with
  until it restarts. Should this process crash, it starts again and looks
  up every entry; a pool that is already running stays as it is.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.Plugin.Host, as: PluginHost
  alias AlterneraProxy.PluginHosts

  @first_retry_ms 1_000
  @max_retry_ms 30_000

  @doc "The `DynamicSupervisor` `kind`'s pools run under."
  @spec pools(module()) :: atom()
  def pools(kind), do: Module.concat(kind, HostPools)

  @doc "The child spec of `kind`'s `DynamicSupervisor` of pools."
  def pools_child_spec(kind) do
    %{
      id: {:pools, kind},
      start: {DynamicSupervisor, :start_link, [[strategy: :one_for_one, name: pools(kind)]]},
      type: :supervisor
    }
  end

  def child_spec(kind),
    do: %{id: {__MODULE__, kind}, start: {__MODULE__, :start_link, [kind]}}

  def start_link(kind),
    do: GenServer.start_link(__MODULE__, kind, name: Module.concat(kind, HostStarter))

  @doc "The names of `kind`'s configured hosts whose tenant is not looked up yet."
  @spec waiting(module()) :: [String.t()]
  def waiting(kind), do: GenServer.call(Module.concat(kind, HostStarter), :waiting)

  @impl true
  def init(kind) do
    waiting =
      Map.new(PluginHosts.configured(kind), fn entry ->
        {entry.name, %{entry: entry, retry_ms: @first_retry_ms, last: nil}}
      end)

    {:ok, %{kind: kind, waiting: waiting, lookups: %{}}, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    {:noreply, Enum.reduce(Map.keys(state.waiting), state, &look_up/2)}
  end

  @impl true
  def handle_info({:start, name}, state), do: {:noreply, look_up(name, state)}

  # A lookup ends by exiting with its answer; any other exit is its failure.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{lookups: lookups} = state)
      when is_map_key(lookups, ref) do
    {name, lookups} = Map.pop(lookups, ref)

    answer =
      case reason do
        {:looked_up, answer} -> answer
        other -> {:error, {:lookup_crashed, other}}
      end

    {:noreply, answered(name, answer, %{state | lookups: lookups})}
  end

  def handle_info(other, state) do
    Logger.debug("Plugin host starter: ignored #{inspect(other)}")
    {:noreply, state}
  end

  @impl true
  def handle_call(:waiting, _from, state),
    do: {:reply, state.waiting |> Map.keys() |> Enum.sort(), state}

  # The lookup reads the application's tenants, which may be slow: it runs
  # in a process of its own, so `waiting/1` and the other entries never wait
  # behind it. Unlinked: a lookup that crashes is that entry's failure.
  defp look_up(name, state) do
    %{entry: %{tenant: slug}} = Map.fetch!(state.waiting, name)

    {_pid, ref} =
      spawn_monitor(fn -> exit({:looked_up, PluginHost.tenant_id_for_slug(slug)}) end)

    %{state | lookups: Map.put(state.lookups, ref, name)}
  end

  defp answered(name, answer, %{kind: kind} = state) do
    %{entry: entry} = waiting = Map.fetch!(state.waiting, name)

    with {:ok, tenant_id} <- answer,
         :ok <- start_pool(kind, entry, tenant_id) do
      if waiting.last != nil,
        do:
          Logger.info(
            "#{kind.host_label()} plugin host #{name}: tenant #{entry.tenant} found, starting"
          )

      %{state | waiting: Map.delete(state.waiting, name)}
    else
      {:error, reason} ->
        log_waiting(kind, entry, reason, waiting)
        Process.send_after(self(), {:start, name}, waiting.retry_ms)

        waiting = %{
          waiting
          | retry_ms: min(waiting.retry_ms * 2, @max_retry_ms),
            last: reason
        }

        %{state | waiting: Map.put(state.waiting, name, waiting)}
    end
  end

  defp start_pool(kind, entry, tenant_id) do
    case DynamicSupervisor.start_child(
           pools(kind),
           PluginHosts.pool_child(kind, entry, tenant_id)
         ) do
      {:ok, _pool} ->
        :ok

      {:error, {:already_started, _pool}} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "#{kind.host_label()} plugin host #{entry.name}: its pool did not start: " <>
            inspect(reason)
        )

        {:error, {:pool_not_started, reason}}
    end
  end

  # The application's tenants not readable yet (it starts after the
  # plugin packages): no error, the usual state at boot.
  defp log_waiting(kind, entry, :not_started, waiting) do
    Logger.debug(
      "#{kind.host_label()} plugin host #{entry.name}: tenants not readable yet; " <>
        "trying again in #{waiting.retry_ms} ms"
    )
  end

  # Once per state: an operator's choice or a slug yet to be given, not a
  # failure to repeat every half minute.
  defp log_waiting(_kind, _entry, reason, %{last: reason}) when reason in [:not_found, :disabled],
    do: :ok

  defp log_waiting(kind, entry, :not_found, _waiting) do
    Logger.warning(
      "#{kind.host_label()} plugin host #{entry.name} not started: no tenant has the slug " <>
        "#{inspect(entry.tenant)}; looking again every #{div(@max_retry_ms, 1000)} s at most"
    )
  end

  defp log_waiting(kind, entry, :disabled, _waiting) do
    Logger.info(
      "#{kind.host_label()} plugin host #{entry.name} not started: tenant " <>
        "#{inspect(entry.tenant)} is disabled; it starts once the tenant is enabled"
    )
  end

  # The pool's own failure is logged where it happened.
  defp log_waiting(_kind, _entry, {:pool_not_started, _reason}, _waiting), do: :ok

  defp log_waiting(kind, entry, reason, waiting) do
    Logger.warning(
      "#{kind.host_label()} plugin host #{entry.name}: tenant #{inspect(entry.tenant)} " <>
        "could not be looked up (#{inspect(reason)}); trying again in #{waiting.retry_ms} ms"
    )
  end
end
