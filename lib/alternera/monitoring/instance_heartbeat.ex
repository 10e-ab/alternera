defmodule Alternera.Monitoring.InstanceHeartbeat do
  @moduledoc """
  Node-level liveness beacon for multi-instance deployments.

  Upserts this instance's row in `instance_registry` every
  `heartbeat_interval_ms/0` (~15s) so the cluster-wide orphan sweeper can tell
  a live instance from a dead one. An instance is considered DEAD once its
  `last_heartbeat_at` is older than `dead_after_ms/0` (~90s); the sweeper then
  closes that instance's still-open connection/session rows.

  ## Placement (do NOT move into the recording island)

  This GenServer lives in the top-level application supervisor, on purpose. If
  it lived inside `RecordingAndCleanupSupervisor` and that island escalated and
  died (its documented failure mode under DB saturation), this node would stop
  heartbeating while still serving traffic — another instance would then
  declare it dead and close its LIVE connection rows. Instance liveness must be
  as independent of the recording subsystem as possible; its only real
  dependency is `Repo`.

  ## Failure handling

  A heartbeat that raises or exits (e.g. DB briefly unavailable) is logged and
  retried on the next tick — never crashes this process. A single missed
  heartbeat is harmless: `dead_after_ms/0` tolerates several consecutive
  misses before an instance is declared dead.
  """
  use GenServer
  require Logger

  alias Alternera.InstanceIdentity
  alias Alternera.Monitoring.InstanceRegistry
  alias Alternera.Settings.Defaults

  @doc "How often this instance writes its heartbeat, in milliseconds."
  def heartbeat_interval_ms, do: Defaults.monitoring(:instance_heartbeat_interval_ms, 15_000)

  @doc """
  How stale a heartbeat may get before its instance is treated as dead, in
  milliseconds. Sized to tolerate several consecutive missed heartbeats
  (transient GC/DB pauses) so a live-but-slow instance is never declared dead.
  """
  def dead_after_ms, do: Defaults.monitoring(:instance_dead_after_ms, 90_000)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, heartbeat_interval_ms())
    started_at = DateTime.utc_now()

    state = %{
      interval: interval,
      instance_id: InstanceIdentity.id(),
      node_name: Atom.to_string(node()),
      started_at: started_at
    }

    # Write the first heartbeat immediately so the registry row exists as soon
    # as the node is up (before the first ~15s tick), then tick periodically.
    # Not without the database, where it would hold up the start:
    # `Proxy.DatabaseHealth` writes the row when that is back.
    if Alternera.Repo.waits_for_connection?(), do: write_heartbeat(state)
    schedule(interval)

    Logger.info(
      "Instance heartbeat started (instance_id=#{state.instance_id}, interval=#{div(interval, 1000)}s)"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:heartbeat, state) do
    write_heartbeat(state)
    schedule(state.interval)
    {:noreply, state}
  end

  @doc """
  Names instances that connections were recorded for and that may be gone for
  good, so that the orphan sweep closes those connections: it goes by the
  registry, and a dead instance leaves that after an hour. One that is
  registered keeps its row, and with it its heartbeat.
  """
  @spec register_gone([String.t()]) :: :ok
  def register_gone([]), do: :ok

  def register_gone(instance_ids) do
    never = ~N[1970-01-01 00:00:00.000000]

    rows =
      for id <- instance_ids do
        %{
          id: Ecto.UUID.bingenerate(),
          instance_id: id,
          node_name: id,
          started_at: never,
          last_heartbeat_at: never,
          inserted_at: never,
          updated_at: never
        }
      end

    Alternera.Repo.insert_all("instance_registry", rows,
      on_conflict: :nothing,
      conflict_target: [:instance_id]
    )

    :ok
  end

  defp schedule(interval), do: Process.send_after(self(), :heartbeat, interval)

  defp write_heartbeat(state) do
    InstanceRegistry.heartbeat(
      %{
        instance_id: state.instance_id,
        node_name: state.node_name,
        started_at: state.started_at,
        last_heartbeat_at: DateTime.utc_now()
      },
      actor: Alternera.SystemActor.new()
    )
    |> case do
      {:ok, _row} ->
        :ok

      {:error, error} ->
        Logger.error("Instance heartbeat write failed (will retry next tick): #{inspect(error)}")
    end
  rescue
    error ->
      Logger.error("Instance heartbeat raised (will retry next tick): #{inspect(error)}")
  catch
    :exit, reason ->
      # Repo pool checkout can exit (rather than raise) while the DB is down;
      # degrade and retry on the next tick instead of crashing.
      Logger.error("Instance heartbeat exited (will retry next tick): #{inspect(reason)}")
  end
end
