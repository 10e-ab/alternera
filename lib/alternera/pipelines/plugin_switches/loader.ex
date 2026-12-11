defmodule Alternera.Pipelines.PluginSwitches.Loader do
  @moduledoc """
  Supervisor child that fills `Pipelines.PluginSwitches`' snapshot from the
  database, re-reads it every `reload_interval_ms/0`, and at once when
  another node announces a change. The periodic re-read carries a change
  to instances that share the database without being an Erlang cluster;
  the announcement only makes it immediate where clustering exists. A
  change made on this node is already in its snapshot, so its own
  announcement is ignored.

  Placed with `SsrfAllowlist.Loader`, after the licence loader has waited
  for the database and ahead of the proxy listeners, so the first request
  sees the switches. If the read fails at boot every plugin is on until a
  re-read succeeds. Once the compile supervisor runs, a tenant whose
  compiled version was built under other pins than the installation
  settings' is taken to interpreted and compiled again
  (`PluginSwitches.follow_pins/0`).
  """

  use GenServer

  # Seconds the boot check waits for the compile supervisor.
  @follow_attempts 300

  require Logger

  alias Alternera.Pipelines.PluginSwitches

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "How often the switches are re-read, in milliseconds (`:plugin_switches_reload_interval_ms`, default one minute)."
  @spec reload_interval_ms() :: pos_integer()
  def reload_interval_ms,
    do: Application.get_env(:alternera, :plugin_switches_reload_interval_ms, 60_000)

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(Alternera.PubSub, PluginSwitches.pubsub_topic())

    # Nothing is prepared yet, so there is nothing to drop.
    case PluginSwitches.read() do
      {:ok, snapshot} ->
        PluginSwitches.put_snapshot(snapshot)

      :error ->
        Logger.error(
          "[PluginSwitches] the switches could not be read at boot; every plugin is on until a re-read succeeds"
        )
    end

    schedule_reload()
    # After init, so the rest of the tree starts meanwhile.
    send(self(), :follow_pins)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:follow_pins, state) do
    attempts = Map.get(state, :follow_attempts, 0) + 1

    case PluginSwitches.follow_pins() do
      :ok ->
        {:noreply, state}

      # The compile supervisor starts later in the tree; a node that never
      # runs one (no proxy) has nothing compiled to follow.
      :not_ready when attempts < @follow_attempts ->
        Process.send_after(self(), :follow_pins, 1_000)
        {:noreply, Map.put(state, :follow_attempts, attempts)}

      :not_ready ->
        Logger.warning(
          "[PluginSwitches] no compile supervisor after #{attempts} s; compiled tenants not checked against the plugin pins"
        )

        {:noreply, state}
    end
  end

  def handle_info(:reload, state) do
    _ = reload()
    schedule_reload()
    {:noreply, state}
  end

  def handle_info({:plugin_switches_changed, origin, _tenant_id}, state) when origin == node(),
    do: {:noreply, state}

  # The writing node has already moved compiled tenants to interpreted.
  def handle_info({:plugin_switches_changed, origin, _tenant_id}, state) do
    Logger.info("[PluginSwitches] switches changed on #{origin}; reloading")
    _ = reload()
    {:noreply, state}
  end

  # A message from a node on newer code during a rolling deploy; a crash
  # here would lose the next announcement.
  def handle_info(message, state) do
    Logger.warning(
      "PluginSwitches.Loader ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # `read/0` logs its own failure; the snapshot is kept. A snapshot that
  # changed drops every pipeline prepared with the old one: a re-read does
  # not know which tenant's switch moved.
  defp reload do
    case PluginSwitches.read() do
      {:ok, snapshot} ->
        if PluginSwitches.put_snapshot(snapshot) == :changed,
          do: PluginSwitches.clear_prepared(nil)

        :ok

      :error ->
        :error
    end
  end

  defp schedule_reload, do: Process.send_after(self(), :reload, reload_interval_ms())
end
