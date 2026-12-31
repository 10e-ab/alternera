defmodule Alternera.StorageUsage do
  @moduledoc """
  The bytes of body files each tenant has on disk, and the disk's free space:
  what a writer of a body file asks before it writes
  (`Alternera.StorageLimits` has the limits).

  A writer claims its bytes (`claim/2`) and keeps only the body's start when
  the claim is refused: `BodyStorage`, `Proxy.BodyTee` (chunk by chunk, so a
  body of unknown length stops where the limit is), `Proxy.RewrittenBodies`,
  `Proxy.WebSocketRecorder` and, for mocks' bodies, `Testing.Test`, which
  refuses the save. The files of bodies held while a pipeline's steps run are
  not counted: `Proxy.HeldDiskBudget` bounds those, and one that is kept is
  counted when it becomes a recording.

  ## How the count stays right

  A row is `{tenant_id, base, delta}` and the count is their sum. `delta`
  only follows what this node writes and removes; `base` is set by measuring
  the tenant's directories, to what was found less the `delta` read when the
  measuring began. So two measurings at once cannot correct the same thing
  twice, and what is written during one is counted (twice at most, until the
  next). Every tenant is measured when the node starts and every 10 minutes;
  one whose files were just deleted is measured at once (`measure_soon/1`).

  Nodes that share the directory see each other's writes only at the next
  measuring, and until a node's first one is done the count starts at 0: a
  tenant can go past its limit by what is written meanwhile.

  The free space is read every 5 seconds. While it is unknown, or this
  process is not running, nothing is refused.
  """

  use GenServer

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.StorageLimits

  @table __MODULE__
  @measure_ms :timer.minutes(10)
  @free_ms 5_000
  @unknown -1
  @warn_every_s 60

  @type refusal :: :tenant_full | :disk_low

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  # -- what a writer asks ------------------------------------------------------

  @doc """
  Counts `bytes` about to be written for the tenant. Refused, nothing is
  counted: `:tenant_full` when they would pass its limit, `:disk_low` when
  the disk has less free space than is to be kept.
  """
  @spec claim(String.t() | nil, non_neg_integer()) :: :ok | {:error, refusal()}
  def claim(tenant_id, bytes) do
    with :ok <- room(tenant_id, bytes), do: add(tenant_id, bytes)
  end

  @doc "Whether a claim of `bytes` would be granted now; counts nothing."
  @spec room(String.t() | nil, non_neg_integer()) :: :ok | {:error, refusal()}
  def room(tenant_id, bytes) do
    cond do
      disk_low?() -> refused(tenant_id, :disk_low)
      full?(tenant_id, bytes) -> refused(tenant_id, :tenant_full)
      true -> :ok
    end
  end

  @doc "Counts `bytes` already written for the tenant."
  @spec add(String.t() | nil, integer()) :: :ok
  def add(nil, _bytes), do: :ok
  def add(_tenant_id, 0), do: :ok

  def add(tenant_id, bytes) do
    id = id(tenant_id)
    :ets.update_counter(@table, id, {3, bytes}, {id, 0, 0})
    :ok
  rescue
    # Not running: nothing is counted until it is back and has measured.
    ArgumentError -> :ok
  end

  @doc "Takes back bytes that were counted and are no longer on disk."
  @spec release(String.t() | nil, non_neg_integer()) :: :ok
  def release(tenant_id, bytes), do: add(tenant_id, -bytes)

  @doc "The bytes of body files the tenant has, as far as this node knows."
  @spec used(String.t() | nil) :: non_neg_integer()
  def used(nil), do: 0

  def used(tenant_id) do
    case :ets.lookup(@table, id(tenant_id)) do
      [{_id, base, delta}] -> max(base + delta, 0)
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Whether the disk has less free space than `StorageLimits.min_free_disk_bytes/0`."
  @spec disk_low?() :: boolean()
  def disk_low? do
    case {StorageLimits.min_free_disk_bytes(), free_bytes()} do
      {0, _free} -> false
      {_floor, nil} -> false
      {floor, free} -> free < floor
    end
  end

  @doc "The free bytes of the body storage directory's disk when last read, nil when unknown."
  @spec free_bytes() :: non_neg_integer() | nil
  def free_bytes do
    with ref when ref != nil <- :persistent_term.get({__MODULE__, :free}, nil),
         bytes when bytes != @unknown <- :atomics.get(ref, 1) do
      bytes
    else
      _unknown -> nil
    end
  end

  # -- measuring ---------------------------------------------------------------

  @doc "Measures the tenant's directories now, in the calling process, and returns the count."
  @spec measure(String.t()) :: non_neg_integer()
  def measure(tenant_id) do
    id = id(tenant_id)
    delta = delta(id)
    base = BodyStorage.tenant_file_bytes(id) - delta

    try do
      unless :ets.update_element(@table, id, {2, base}),
        do: :ets.update_counter(@table, id, {2, base}, {id, 0, 0})
    rescue
      ArgumentError -> :ok
    end

    used(id)
  end

  @doc "Has the tenant measured in the background: its files were just deleted."
  @spec measure_soon(String.t()) :: :ok
  def measure_soon(tenant_id), do: GenServer.cast(__MODULE__, {:measure, id(tenant_id)})

  defp delta(id) do
    :ets.lookup_element(@table, id, 3, 0)
  rescue
    ArgumentError -> 0
  end

  # -- private -----------------------------------------------------------------

  defp full?(nil, _bytes), do: false

  defp full?(tenant_id, bytes) do
    case StorageLimits.max_bytes(tenant_id, :recorded_files) do
      0 -> false
      limit -> used(tenant_id) + bytes > limit
    end
  end

  # One line a minute for a tenant: a full one is refused at every body.
  defp refused(tenant_id, reason) do
    now = System.monotonic_time(:second)
    key = {:warned, tenant_id, reason}

    if now - warned_at(key, now) >= @warn_every_s do
      :ets.insert(@table, {key, now})
      Logger.warning("[StorageUsage] " <> said(tenant_id, reason))
    end

    {:error, reason}
  rescue
    ArgumentError -> {:error, reason}
  end

  defp warned_at(key, now), do: :ets.lookup_element(@table, key, 2, now - @warn_every_s)

  defp said(tenant_id, :tenant_full) do
    "tenant #{tenant_id} has #{used(tenant_id)} bytes of body files, its limit is " <>
      "#{StorageLimits.max_bytes(tenant_id, :recorded_files)}: large bodies are cut short"
  end

  defp said(_tenant_id, :disk_low) do
    "the body storage disk has #{free_bytes()} bytes free, less than the " <>
      "#{StorageLimits.min_free_disk_bytes()} to keep: large bodies are cut short"
  end

  # A tenant id is a UUID, as text or as its 16 bytes.
  defp id(<<_::128>> = raw), do: Ecto.UUID.cast!(raw)
  defp id(tenant_id), do: tenant_id

  # -- server ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      write_concurrency: true,
      read_concurrency: true
    ])

    free = :atomics.new(1, signed: true)
    :atomics.put(free, 1, @unknown)
    :persistent_term.put({__MODULE__, :free}, free)

    send(self(), :read_free)
    send(self(), :measure_all)
    {:ok, %{free: free, read?: false, pending: MapSet.new(), measuring: nil}}
  end

  @impl true
  def handle_cast({:measure, id}, state),
    do: {:noreply, state |> Map.update!(:pending, &MapSet.put(&1, id)) |> measure_next()}

  @impl true
  def handle_info(:read_free, state) do
    known? = :atomics.get(state.free, 1) != @unknown
    :atomics.put(state.free, 1, read_free(known? or not state.read?))
    Process.send_after(self(), :read_free, @free_ms)
    {:noreply, %{state | read?: true}}
  end

  def handle_info(:measure_all, state) do
    counted = for {id, _base, _delta} <- :ets.tab2list(@table), do: id
    ids = MapSet.new(BodyStorage.tenant_ids_with_files() ++ counted)
    Process.send_after(self(), :measure_all, @measure_ms)
    {:noreply, state |> Map.update!(:pending, &MapSet.union(&1, ids)) |> measure_next()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{measuring: ref} = state) do
    if reason != :normal,
      do: Logger.error("[StorageUsage] measuring body files failed: #{inspect(reason)}")

    {:noreply, measure_next(%{state | measuring: nil})}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Logged when it becomes unknown, not at every reading.
  defp read_free(log?) do
    case BodyStorage.free_bytes() do
      {:ok, bytes} ->
        bytes

      {:error, reason} ->
        if log?,
          do: Logger.warning("[StorageUsage] free disk space unknown: #{inspect(reason)}")

        @unknown
    end
  end

  # One process measures at a time, beside this one, which reads the free
  # space meanwhile.
  defp measure_next(%{measuring: nil, pending: pending} = state) do
    if MapSet.size(pending) == 0 do
      state
    else
      {_pid, ref} = spawn_monitor(fn -> Enum.each(pending, &measure/1) end)
      %{state | measuring: ref, pending: MapSet.new()}
    end
  end

  defp measure_next(state), do: state
end
