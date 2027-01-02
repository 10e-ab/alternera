defmodule Alternera.Proxy.RecordingSpool.Replayer do
  @moduledoc """
  Stores what the recording spool holds when the database can take it, the
  oldest segment first, one frame at a time (`RecordingSpool.Store`).

  ## When

  Live traffic goes first. Before each frame it looks at the load, and waits
  a second while

    * the database is away or cannot save (`DatabaseHealth`), `:database`;
    * a recording buffer is above its low mark, `:buffers`: what is in memory
      goes before what is on disk;
    * the recordings' connections to the database are all busy, `:pool`;
    * the processor is above 85 %, `:processor`.

  Otherwise it goes on, at most `:recording_spool_rows_per_second` rows a
  second (5,000). There is no limit to the wait: a spool that stays fills up,
  and above 80 % of its room the installation is warned (armed again below
  70 %).

  A segment is removed when every frame of it is in the database. One that
  cannot be read, because its key is gone, it is damaged or the disk does not
  give it, is kept aside under another name and the replay goes on with the
  next. A frame that fails ten times with an error that is not known to
  be the database's has its rows stored one by one, and those that fail again
  are left out (`Store.frame/3`).

  ## When it is done

  The connections an earlier run of this node left open in the spool are
  closed (`ConnectionCleanupWorker.sweep_again/0`), those of another instance
  by the orphan sweep when it is gone (`InstanceHeartbeat.register_gone/1`),
  and the installation and each tenant are told how much was stored.
  """

  use GenServer

  require Logger

  alias Alternera.InstanceIdentity
  alias Alternera.Monitoring.InstanceHeartbeat
  alias Alternera.Monitoring.SystemNotifications
  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.ConnectionCleanupWorker
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingSpool.Segment
  alias Alternera.Proxy.RecordingSpool.Store
  alias Alternera.Proxy.RecordingWatermark
  alias Alternera.Proxy.WebSocketMessageBuffer
  alias Alternera.StorageLimits

  @wait_ms 1_000
  @rows_per_second 5_000
  @busy_processor 85.0
  @trial_timeout_ms 60_000
  @tries 10
  # The node has no room for another open file or for memory: not the file's fault.
  @node_errors [:emfile, :enfile, :enomem]
  @buffers [ExchangeBuffer, ConnectionBuffer, WebSocketMessageBuffer]
  @filling_reference "recording_spool_filling"
  @stored_reference "recording_spool_stored"

  @type wait :: :database | :buffers | :pool | :processor
  @type status :: %{
          state: :idle | :replaying | {:waiting, wait()},
          stored: non_neg_integer(),
          expired: non_neg_integer(),
          refused: non_neg_integer()
        }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "What it is doing, and what it has stored since the spool was last empty."
  @spec status(atom()) :: status()
  def status(replayer \\ __MODULE__) do
    case :ets.lookup(replayer, :status) do
      [{:status, status}] -> status
      [] -> Map.put(Store.none(), :state, :idle)
    end
  rescue
    ArgumentError -> Map.put(Store.none(), :state, :idle)
  end

  @doc """
  Stores at most `max` rows from the spool now, whatever the load, to learn
  whether the database takes them. `:ok` with nothing on disk too.
  """
  @spec trial(GenServer.server(), pos_integer()) :: :ok | {:error, term()}
  def trial(replayer \\ __MODULE__, max) do
    GenServer.call(replayer, {:trial, max}, @trial_timeout_ms)
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    :ets.new(name, [:named_table, :protected, read_concurrency: true])

    state = %{
      table: name,
      spool: opts[:spool] || RecordingSpool,
      ready: opts[:ready] || (&reason_to_wait/1),
      reading: nil,
      tenants: %{},
      cpu: nil,
      episode: nil,
      # Whether the database was offline while something was on disk.
      outage?: false,
      # nil until the warning an earlier run left is known to be right or gone.
      warned?: nil,
      # How often the frame it is at has failed with an unknown error.
      tries: 0
    }

    Process.send_after(self(), :step, opts[:first_step_ms] || @wait_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:trial, max}, _from, state) do
    case next_frame(state) do
      {:frame, frame, _next, state} -> {:reply, Store.trial(frame, max, state.tenants), state}
      {:empty, state} -> {:reply, :ok, state}
      # Something in the files, which says nothing about the database.
      {:skip, state} -> {:reply, :ok, state}
      {:error, _reason, state} -> {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:step, state) do
    {delay, state} = step(warn_when_filling(state))
    Process.send_after(self(), :step, delay)
    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.warning(
      "[RecordingSpool.Replayer] unexpected message ignored: #{inspect(message, limit: 20)}"
    )

    {:noreply, state}
  end

  defp step(state) do
    if state.reading == nil and RecordingSpool.empty?(state.spool) do
      {@wait_ms, finish(state)}
    else
      state = %{state | outage?: state.outage? or DatabaseHealth.offline?()}

      case state.ready.(state.cpu) do
        {nil, cpu} -> store_next(%{state | cpu: cpu})
        {reason, cpu} -> {@wait_ms, show(%{state | cpu: cpu}, {:waiting, reason})}
      end
    end
  end

  defp store_next(state) do
    started = System.monotonic_time(:millisecond)
    state = state |> begin_episode() |> show(:replaying)

    case next_frame(state) do
      {:frame, frame, next, state} ->
        case Store.frame(frame, state.tenants, state.tries >= @tries - 1) do
          {:ok, counts, tenants} ->
            state = %{
              state
              | tenants: tenants,
                tries: 0,
                reading: %{state.reading | offset: next},
                episode: state.episode |> count(frame.tenant, counts) |> add_instances(frame)
            }

            {pause(frame.rows, started), state}

          {:error, error, tenants} ->
            Logger.warning(
              "[RecordingSpool.Replayer] the database did not take a batch from disk; it is " <>
                "tried again: #{inspect(error, limit: 20)}"
            )

            tries = if Store.outage?(error), do: state.tries, else: state.tries + 1
            {@wait_ms, show(%{state | tenants: tenants, tries: tries}, {:waiting, :database})}
        end

      {:skip, state} ->
        {0, state}

      {:empty, state} ->
        {0, state}

      {:error, reason, state} ->
        Logger.error("[RecordingSpool.Replayer] could not read the spool: #{inspect(reason)}")
        {@wait_ms, state}
    end
  end

  # What is left of the time these rows may take at the bounded rate.
  defp pause(rows, started) do
    rate = Application.get_env(:alternera, :recording_spool_rows_per_second, @rows_per_second)
    max(div(rows * 1_000, rate) - (System.monotonic_time(:millisecond) - started), 0)
  end

  # -- reading -----------------------------------------------------------------

  # The next frame to store, its segment opened first when none is.
  defp next_frame(%{reading: nil} = state) do
    case RecordingSpool.oldest(state.spool) do
      {:ok, ref} -> open(ref, state)
      :empty -> {:empty, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp next_frame(%{reading: reading} = state) do
    case Segment.read(reading.device, reading.segment, reading.offset) do
      {:ok, frame, next} ->
        {:frame, frame, next, state}

      :eof ->
        {:skip, close(state, &RecordingSpool.done(state.spool, &1))}

      {:torn, bytes} ->
        Logger.warning(
          "[RecordingSpool.Replayer] segment #{reading.ref.id} ends in #{bytes} bytes of a " <>
            "batch that was being written when the node stopped; those recordings are lost"
        )

        {:skip, close(state, &RecordingSpool.done(state.spool, &1))}

      {:bad_frame, rows, next} ->
        Logger.error(
          "[RecordingSpool.Replayer] #{rows} rows in segment #{reading.ref.id} at byte " <>
            "#{reading.offset} do not match their checksum and are passed over"
        )

        {:skip, %{state | reading: %{reading | offset: next, damaged: reading.damaged + 1}}}

      {:error, reason} when reason in @node_errors ->
        {:error, reason, state}

      {:error, reason} ->
        {:skip, close(state, &RecordingSpool.set_aside(state.spool, &1, reason))}
    end
  end

  defp open(ref, state) do
    case Segment.open(ref.path, RecordingSpool.keys(state.spool)) do
      {:ok, device, segment} ->
        reading = %{
          ref: ref,
          device: device,
          segment: segment,
          offset: Segment.header_bytes(),
          damaged: 0
        }

        next_frame(%{state | reading: reading})

      {:error, reason} when reason in @node_errors ->
        {:error, reason, state}

      {:error, :enoent} ->
        Logger.error(
          "[RecordingSpool.Replayer] segment #{ref.id} is gone from the disk; what it held " <>
            "and was not stored yet is lost, unless another node took it over"
        )

        dropped(RecordingSpool.done(state.spool, ref.id), state)

      {:error, reason} ->
        dropped(RecordingSpool.set_aside(state.spool, ref.id, reason), state)
    end
  end

  defp dropped(:ok, state), do: {:skip, state}
  # The writer did not answer.
  defp dropped({:error, error}, state), do: {:error, error, state}

  # A segment with a frame that does not read is not removed: it is the only
  # copy of what that frame held.
  defp close(%{reading: reading} = state, remove) do
    :file.close(reading.device)

    if reading.damaged > 0,
      do: RecordingSpool.set_aside(state.spool, reading.ref.id, {:bad_frames, reading.damaged}),
      else: remove.(reading.ref.id)

    earlier? = state.episode != nil and (state.episode.earlier? or not reading.ref.this_run?)
    %{state | reading: nil, episode: state.episode && %{state.episode | earlier?: earlier?}}
  end

  # -- an episode: from the first frame until the spool is empty ---------------

  defp begin_episode(%{episode: nil} = state) do
    :erlang.system_flag(:scheduler_wall_time, true)
    status = RecordingSpool.status(state.spool)

    Logger.info(
      "[RecordingSpool.Replayer] storing #{status.rows} rows from disk " <>
        "(#{StorageLimits.said(status.bytes)})"
    )

    %{
      state
      | episode: %{
          started: System.monotonic_time(:millisecond),
          counts: Store.none(),
          tenants: %{},
          instances: MapSet.new(),
          earlier?: false
        }
    }
  end

  defp begin_episode(state), do: state

  defp count(episode, tenant, counts) do
    add = fn a, b -> Map.merge(a, b, fn _key, x, y -> x + y end) end

    %{
      episode
      | counts: add.(episode.counts, counts),
        tenants: Map.update(episode.tenants, tenant, counts, &add.(&1, counts))
    }
  end

  # The other instances whose connections it has stored.
  defp add_instances(episode, frame) do
    ids =
      for {:rows, _table, rows} <- frame.entries,
          %{instance_id: id} when is_binary(id) <- rows,
          id != InstanceIdentity.id(),
          into: episode.instances,
          do: id

    %{episode | instances: ids}
  end

  defp finish(%{episode: nil} = state), do: show(state, :idle)

  defp finish(%{episode: episode} = state) do
    seconds = div(System.monotonic_time(:millisecond) - episode.started, 1_000)
    Logger.info("[RecordingSpool.Replayer] done in #{seconds} s: #{said(episode.counts)}")

    :telemetry.execute(
      [:alternera, :recording_spool, :replayed],
      Map.put(episode.counts, :duration_s, seconds),
      %{}
    )

    if episode.earlier?, do: ConnectionCleanupWorker.sweep_again()

    guarded("have the connections of other instances closed", fn ->
      episode.instances |> MapSet.to_list() |> InstanceHeartbeat.register_gone()
    end)

    guarded("tell what was stored", fn -> tell(episode, state.outage?) end)
    show(%{state | episode: nil, tenants: %{}, outage?: false}, :idle)
  end

  defp tell(episode, outage?) do
    notify(
      reference(@stored_reference),
      :info,
      "Recordings from disk have been stored",
      told(episode.counts, outage?),
      category: :system
    )

    for {tenant, counts} <- episode.tenants,
        id = Ecto.UUID.load!(tenant),
        # A deleted tenant has nobody to tell.
        counts.stored + counts.refused > 0 do
      notify(
        "#{reference(@stored_reference)}:#{id}",
        :info,
        "Recordings from disk have been stored",
        told(counts, outage?),
        tenant_id: id,
        category: :system,
        link: "/tenants/#{id}?tenants_tab=settings",
        link_text: "Settings"
      )
    end
  end

  # Each time is news: one that was acknowledged the last time is shown again.
  defp notify(reference, severity, title, message, opts) do
    SystemNotifications.resolve(reference, Keyword.take(opts, [:tenant_id, :category]))
    SystemNotifications.upsert(reference, severity, title, message, opts)
  end

  # Each instance has its own.
  defp reference(name), do: "#{name}:#{InstanceIdentity.id()}"

  @doc """
  What a notification says of `counts`. Rows go to disk when the database is
  merely slow or its disk is full too, so only after an outage is it "back". A
  row is a request, a connection, or a pipeline's or a test's run.
  """
  @spec told(Store.counts(), boolean()) :: String.t()
  def told(counts, outage?) do
    {back, while} =
      if outage?,
        do: {"The database is back. ", "during the outage"},
        else: {"", "while the database could not take more"}

    {records, are} = if counts.stored == 1, do: {"record", "is"}, else: {"records", "are"}

    left_out =
      for {count, why} <- [
            {counts.expired, "past their retention or of a deleted tenant"},
            {counts.refused, "refused by the database"}
          ],
          count > 0,
          do: " Not stored: #{count} #{why}."

    "#{back}#{counts.stored} #{records} saved to disk #{while} #{are} now in the database.#{left_out}"
  end

  defp said(counts) do
    [
      "#{counts.stored} rows were stored",
      counts.expired > 0 && "#{counts.expired} were past their retention or of a deleted tenant",
      counts.refused > 0 && "#{counts.refused} were refused by the database"
    ]
    |> Enum.filter(& &1)
    |> Enum.join(", ")
  end

  defp show(state, doing) do
    counts = if state.episode, do: state.episode.counts, else: Store.none()
    :ets.insert(state.table, {:status, Map.put(counts, :state, doing)})
    state
  end

  # -- the load ----------------------------------------------------------------

  @doc """
  Why what was kept through an outage has to wait now, or nil, and the
  processor's times for the next question. Pipelines' stores ask it too.
  """
  @spec reason_to_wait(map() | nil) :: {wait() | nil, map()}
  def reason_to_wait(previous) do
    {cpu, reading} = processor(previous)

    reason =
      cond do
        not DatabaseHealth.up?() -> :database
        Enum.any?(@buffers, &RecordingWatermark.above_low_water?(&1.watermark())) -> :buffers
        pool_busy?() -> :pool
        cpu > @busy_processor -> :processor
        true -> nil
      end

    {reason, reading}
  end

  # The busier of the two kinds of schedulers since the previous reading, in
  # percent: the normal ones, which carry the traffic, and the dirty ones, on
  # which TLS and the compression run. 0 for the first reading.
  defp processor(previous) do
    normal = :erlang.system_info(:schedulers)

    now =
      case :erlang.statistics(:scheduler_wall_time) do
        :undefined -> %{}
        times -> Map.new(times, fn {id, active, total} -> {id, {active, total}} end)
      end

    busiest =
      for(
        {id, {active, total}} <- now,
        {active0, total0} <- [(previous || %{})[id]],
        do: {id <= normal, active - active0, total - total0}
      )
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {_kind, times} ->
        100 * Enum.sum_by(times, &elem(&1, 1)) / max(Enum.sum_by(times, &elem(&1, 2)), 1)
      end)
      |> Enum.max(fn -> 0.0 end)

    {busiest, now}
  end

  defp pool_busy? do
    %{pid: pool} = Ecto.Adapter.lookup_meta(Alternera.TrafficRepo)

    pool
    |> DBConnection.get_connection_metrics()
    |> Enum.any?(&(&1.ready_conn_count == 0 or &1.checkout_queue_length > 0))
  rescue
    # No such pool, or one that cannot tell (the tests' sandbox).
    _error -> false
  catch
    :exit, _reason -> true
  end

  # -- the warning -------------------------------------------------------------

  # Said in the log at once and in a notification when the database can take
  # one: `warned?` is set by the notification's own success.
  defp warn_when_filling(state) do
    status = RecordingSpool.status(state.spool)
    percent = status.bytes * 100 / status.max_bytes

    cond do
      state.warned? != true and percent >= 80 -> warn(state, status)
      state.warned? != false and percent < 70 -> withdraw(state)
      true -> state
    end
  end

  defp warn(state, status) do
    message =
      "The recording spool on #{node()} holds #{StorageLimits.said(status.bytes)} of its " <>
        "#{StorageLimits.said(status.max_bytes)}. When it is full, each tenant that spools is " <>
        "treated by its choice for a full disk."

    if state.warned? != :logged, do: Logger.warning("[RecordingSpool.Replayer] " <> message)

    told? =
      DatabaseHealth.up?() and
        guarded("warn of a filling spool", fn ->
          SystemNotifications.upsert(
            reference(@filling_reference),
            :warning,
            "The recording spool is filling up",
            message,
            category: :system
          ) != :error
        end) == true

    %{state | warned?: told? || :logged}
  end

  defp withdraw(%{warned?: :logged} = state), do: %{state | warned?: false}

  defp withdraw(state) do
    if DatabaseHealth.up?() do
      guarded("withdraw the spool warning", fn ->
        SystemNotifications.resolve(reference(@filling_reference), category: :system)
      end)

      %{state | warned?: false}
    else
      state
    end
  end

  # A notification that cannot be written costs the replay nothing.
  defp guarded(what, fun) do
    fun.()
  rescue
    error ->
      Logger.error("[RecordingSpool.Replayer] could not #{what}: #{Exception.message(error)}")
      :error
  catch
    :exit, reason ->
      Logger.error("[RecordingSpool.Replayer] could not #{what}: #{inspect(reason)}")
      :error
  end
end
