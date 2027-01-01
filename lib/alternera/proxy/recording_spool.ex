defmodule Alternera.Proxy.RecordingSpool do
  @moduledoc """
  Recordings on disk: where the recording buffers put the rows of tenants
  that chose Spool to disk when memory is full, and every tenant's when the
  node stops while the database is away. `RecordingSpool.Replayer` stores
  them when the database keeps up again.

  ## Who does what

  A buffer's flusher (`RecordingFlusher`) decides that rows go to disk and
  hands each tenant's to `append/4` from a task. The task encodes, compresses
  and encrypts them (`RecordingSpool.Segment`), so that work is spread over
  the schedulers; this process, the one writer, appends the finished frames
  to the current segment, in the order they come. `append/4` returns when the
  operating system has the bytes, so a crash of the node loses nothing of
  them; once a second they are flushed to the disk itself, which bounds what
  a power failure takes to the last second.

  There is one stream of segments for a node, whatever buffer the rows come
  from: a connection's row is then always read back before the changes that
  followed it. A segment is closed at 64 MB or when the replayer asks for it,
  and is never written again; after a restart a new one is begun.

  ## The directory

  `ALTERNERA_RECORDING_SPOOL_DIR` (by default `recording_spool` beside the
  body files), with a directory in it for each run of each instance, so that two
  nodes never write to the same one, also when both have the same instance id.
  A writer touches the `alive` file of its directory every five seconds and
  removes it when it stops. The segments of a directory nobody writes to
  any more are moved to the directory of a writer that is running:

    * of an earlier run of the same instance at once when it was stopped, and
      when it was killed once its `alive` file has stood still for 30 seconds;
    * of another instance after ten minutes, so that one that never comes back
      leaves nothing unrecorded.

  A writer that was taken for gone and was not finds its segment moved at its
  next write, and begins a new one.

  ## Full

  The spool has no room when its files reach the installation's limit, when
  the disk has less free space than `StorageLimits.min_free_disk_bytes/0`, or
  for ten seconds after a write failed. Above half the limit a tenant also
  has no room past its share, the limit divided by the tenants with something
  in the spool, as in the memory buffers (`RecordingWatermark`). A tenant
  without room is treated by its `spool_full_policy` (`outage_policy/1`).

  Turning the offline mode off stops new rows, not the replay of those that
  are on disk.
  """

  use GenServer

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.RecordingSpool.Segment
  alias Alternera.Proxy.SealedTerm
  alias Alternera.Settings
  alias Alternera.StorageLimits

  @segment_bytes 64 * 1_048_576
  @tick_ms 1_000
  @disk_ms 5_000
  @write_retry_ms 10_000
  @stale_after_s 600
  @call_timeout_ms 30_000
  @adopt_ms 5_000
  # An earlier run's `alive` file, touched every `@disk_ms`, that stands still.
  @silent_ms 30_000
  @extension ".spool"
  @no_tenant "00000000-0000-0000-0000-000000000000"

  # The counters readers share with the writer.
  @bytes 1
  @rows 2
  @blocked 3
  @reasons %{0 => nil, 1 => :limit, 2 => :disk_low, 3 => :write_failed}
  @codes Map.new(@reasons, fn {code, reason} -> {reason, code} end)

  @type reason :: :limit | :disk_low | :write_failed
  @type segment_ref :: %{id: String.t(), path: Path.t(), this_run?: boolean()}
  @type status :: %{
          running: boolean(),
          enabled: boolean(),
          bytes: non_neg_integer(),
          rows: non_neg_integer(),
          max_bytes: pos_integer(),
          blocked: reason() | nil,
          tenants: %{String.t() => non_neg_integer()}
        }

  @doc "The tenant of a frame whose tenant is not known, as its raw bytes."
  @spec no_tenant() :: binary()
  def no_tenant, do: Ecto.UUID.dump!(@no_tenant)

  # -- what the traffic asks ---------------------------------------------------

  @doc """
  What `tenant_id`'s traffic does now at a full recording buffer: its
  `database_outage_policy`, where Spool to disk is `:hold` while the spool has
  room (the producer waits only until rows have been moved to disk) and while
  the offline mode is off, and its `spool_full_policy` when it has none.
  """
  @spec outage_policy(String.t() | nil) :: :hold | :pass | :refuse
  def outage_policy(tenant_id) do
    case Settings.get_database_outage_policy(tenant_id) do
      :spool ->
        if enabled?() and not room?(tenant_id),
          do: Settings.get_spool_full_policy(tenant_id),
          else: :hold

      policy ->
        policy
    end
  end

  @doc "Whether rows of `tenant_id` go to disk now: its choice, the offline mode, and room."
  @spec spools?(String.t() | nil) :: boolean()
  def spools?(tenant_id) do
    tenant_id != nil and Settings.get_database_outage_policy(tenant_id) == :spool and
      enabled?() and room?(tenant_id)
  end

  @doc "Whether the offline mode is on and the writer runs."
  @spec enabled?(atom()) :: boolean()
  def enabled?(spool \\ __MODULE__) do
    case shared(spool) do
      nil -> false
      shared -> shared.config.enabled?.()
    end
  end

  @doc "Whether the spool takes more rows of `tenant_id`."
  @spec room?(atom(), String.t()) :: boolean()
  def room?(spool \\ __MODULE__, tenant_id) do
    case shared(spool) do
      nil -> false
      shared -> blocked(shared) == nil and share_left?(shared, tenant_id)
    end
  end

  defp share_left?(shared, tenant_id) do
    max = shared.config.max_bytes.()

    if :atomics.get(shared.counters, @bytes) <= div(max, 2) do
      true
    else
      tenants = tenant_bytes(shared)
      used = Map.get(tenants, tenant_id, 0)
      others = tenants |> Map.delete(tenant_id) |> map_size()
      used < div(max, others + 1)
    end
  end

  # -- writing -----------------------------------------------------------------

  @doc """
  Writes `entries`, which hold `rows` rows of `tenant_id`, and returns when
  the operating system has them. An error (logged) leaves the rows the
  caller's.

  `force: true` asks neither for room nor whether the mode is on: for what is
  left in memory when the node stops, and for the changes of a connection whose
  row is here. Only the disk itself refuses then. `tenant_id` nil is for a
  change whose connection's tenant is not known. `:spool` names another writer.
  """
  @spec append(String.t() | nil, non_neg_integer(), [term()], keyword()) ::
          :ok | {:error, term()}
  def append(tenant_id, rows, entries, opts \\ []) do
    spool = Keyword.get(opts, :spool, __MODULE__)
    force? = Keyword.get(opts, :force, false)
    shared = shared(spool)

    cond do
      rows == 0 -> :ok
      shared == nil -> {:error, :not_running}
      not force? and not shared.config.enabled?.() -> {:error, :disabled}
      not force? and not room?(spool, tenant_id) -> {:error, :full}
      true -> write(shared, Ecto.UUID.dump!(tenant_id || @no_tenant), rows, entries)
    end
  end

  defp write(shared, tenant, rows, entries) do
    with {:ok, {id, segment, sequences}} <- current(shared) do
      frame =
        segment
        |> Segment.encode(:atomics.add_get(sequences, 1, 1), tenant, rows, entries)
        |> IO.iodata_to_binary()

      case call(shared.name, {:write, id, frame, tenant, rows}) do
        # The segment was closed while the frame was made for it.
        {:error, :closed} -> write(shared, tenant, rows, entries)
        answer -> answer
      end
    end
  end

  defp current(shared) do
    case :ets.lookup(shared.table, :current) do
      [{:current, current}] -> {:ok, current}
      [] -> call(shared.name, :open)
    end
  rescue
    ArgumentError -> {:error, :not_running}
  end

  defp call(spool, message) do
    GenServer.call(spool, message, @call_timeout_ms)
  catch
    :exit, reason ->
      Logger.error("[RecordingSpool] the writer did not answer: #{inspect(reason)}")
      {:error, :not_running}
  end

  # -- reading back ------------------------------------------------------------

  @doc """
  The oldest segment, closed if it is the one being written. `:empty` when
  nothing is on disk. The segment stays until `done/2` or `set_aside/3`.
  """
  @spec oldest(atom()) :: {:ok, segment_ref()} | :empty | {:error, term()}
  def oldest(spool \\ __MODULE__), do: call(spool, :oldest)

  @doc "Every row of the segment is in the database: removes it."
  @spec done(atom(), String.t()) :: :ok | {:error, term()}
  def done(spool \\ __MODULE__, id), do: call(spool, {:done, id})

  @doc """
  The segment cannot be read: it is renamed, so that it is not tried again and
  not lost either, and no longer counts against the limit.
  """
  @spec set_aside(atom(), String.t(), term()) :: :ok | {:error, term()}
  def set_aside(spool \\ __MODULE__, id, reason), do: call(spool, {:set_aside, id, reason})

  @doc "The keys segments may be encrypted with, the one in use first."
  @spec keys(atom()) :: [binary()]
  def keys(spool \\ __MODULE__) do
    case shared(spool) do
      nil -> []
      shared -> shared.config.keys.()
    end
  end

  @doc "What is on disk, and whether more may come."
  @spec status(atom()) :: status()
  def status(spool \\ __MODULE__) do
    case shared(spool) do
      nil ->
        %{
          running: false,
          enabled: false,
          bytes: 0,
          rows: 0,
          max_bytes: DatabaseOfflineMode.spool_max_bytes(),
          blocked: nil,
          tenants: %{}
        }

      shared ->
        %{
          running: true,
          enabled: shared.config.enabled?.(),
          bytes: :atomics.get(shared.counters, @bytes),
          rows: :atomics.get(shared.counters, @rows),
          max_bytes: shared.config.max_bytes.(),
          blocked: blocked(shared),
          tenants: tenant_bytes(shared)
        }
    end
  end

  @doc "Whether nothing is on disk."
  @spec empty?(atom()) :: boolean()
  def empty?(spool \\ __MODULE__) do
    case shared(spool) do
      nil -> true
      shared -> :atomics.get(shared.counters, @bytes) == 0
    end
  end

  # What every reader needs without asking the writer.
  defp shared(spool) do
    case :persistent_term.get({__MODULE__, spool}, nil) do
      nil -> nil
      shared -> if :ets.whereis(shared.table) == :undefined, do: nil, else: shared
    end
  end

  # The limit is compared here and not kept as a flag: it can be changed.
  defp blocked(shared) do
    case :atomics.get(shared.counters, @blocked) do
      0 ->
        if :atomics.get(shared.counters, @bytes) >= shared.config.max_bytes.(), do: :limit

      code ->
        @reasons[code]
    end
  end

  defp tenant_bytes(shared) do
    for [tenant, bytes] <- :ets.match(shared.table, {{:tenant, :"$1"}, :"$2"}),
        bytes > 0,
        into: %{},
        do: {Ecto.UUID.load!(tenant), bytes}
  rescue
    ArgumentError -> %{}
  end

  # -- server ------------------------------------------------------------------

  @doc """
  Starts the writer. The options are for a test that runs one of its own:
  `:name`, `:dir`, `:segment_bytes` and `:silent_ms`, and as functions `:enabled?`,
  `:max_bytes`, `:keys`, `:free_bytes` and `:min_free_bytes`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc "The directory the instances' spools are in."
  @spec root_dir() :: Path.t()
  def root_dir do
    case Application.get_env(:alternera, :storage_paths, [])[:recording_spool_dir] do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _unset -> Path.join(Path.dirname(Alternera.BodyStorage.storage_root()), "recording_spool")
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    name = opts[:name]
    root = opts[:dir] || root_dir()

    config = %{
      enabled?: opts[:enabled?] || (&DatabaseOfflineMode.enabled?/0),
      max_bytes: opts[:max_bytes] || (&DatabaseOfflineMode.spool_max_bytes/0),
      keys: opts[:keys] || (&DatabaseOfflineMode.encryption_keys/0)
    }

    table =
      :ets.new(Module.concat(name, Table), [:named_table, :protected, read_concurrency: true])

    counters = :atomics.new(3, signed: true)
    shared = %{name: name, table: table, counters: counters, config: config}

    run_id = Uniq.UUID.uuid7(:raw)
    instance = directory_name(InstanceIdentity.id())

    state = %{
      shared: shared,
      root: root,
      instance: instance,
      dir: Path.join(root, instance <> "." <> Base.encode16(run_id, case: :lower)),
      silent_ms: opts[:silent_ms] || @silent_ms,
      # The `alive` files of this instance's other runs: {mtime, seen since}
      seen: %{},
      free_bytes: opts[:free_bytes] || fn -> free_bytes(root) end,
      min_free_bytes: opts[:min_free_bytes] || (&StorageLimits.min_free_disk_bytes/0),
      segment_bytes: opts[:segment_bytes] || @segment_bytes,
      run_id: run_id,
      # Closed segments, oldest first: {id, %{path, bytes, rows, tenants}}
      closed: [],
      open: nil,
      dirty?: false,
      write_failed_at: nil,
      disk_checked_at: nil,
      adopted_at: nil
    }

    state = adopt(state)
    :persistent_term.put({__MODULE__, name}, shared)
    {:ok, _timer} = :timer.send_interval(@tick_ms, :tick)
    {:ok, check_disk(state)}
  end

  @impl true
  def handle_call(:open, _from, state) do
    case ensure_open(state) do
      {:ok, state} -> {:reply, {:ok, :ets.lookup_element(state.shared.table, :current, 2)}, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:write, id, frame, tenant, rows}, _from, %{open: %{id: id}} = state) do
    case File.exists?(state.open.path) && write_frame(state.open, frame) do
      false ->
        Logger.error(
          "[RecordingSpool] #{state.open.path} is gone, removed or taken over by another node; " <>
            "a new segment is begun"
        )

        {:reply, {:error, :closed}, close(state)}

      :ok ->
        open = count(state.open, tenant, rows, byte_size(frame))
        add(state.shared, tenant, rows, byte_size(frame))
        state = %{state | open: open, dirty?: true}
        {:reply, :ok, if(open.bytes >= state.segment_bytes, do: close(state), else: state)}

      {:error, reason} ->
        {:reply, {:error, reason}, write_failed(state, reason)}
    end
  end

  def handle_call({:write, _closed, _frame, _tenant, _rows}, _from, state),
    do: {:reply, {:error, :closed}, state}

  def handle_call(:oldest, _from, state) do
    state = if state.closed == [], do: close(state), else: state

    case state.closed do
      [] ->
        {:reply, :empty, state}

      [{id, segment} | _rest] ->
        {:reply, {:ok, %{id: id, path: segment.path, this_run?: segment.this_run?}}, state}
    end
  end

  def handle_call({:done, id}, _from, state) do
    forget(state, id, fn path -> File.rm(path) end)
  end

  def handle_call({:set_aside, id, reason}, _from, state) do
    Logger.error(
      "[RecordingSpool] segment #{id} cannot be read (#{inspect(reason)}); it is kept as " <>
        "#{id}.unreadable in #{state.dir} and its recordings are not stored"
    )

    forget(state, id, fn path -> File.rename(path, Path.rootname(path) <> ".unreadable") end)
  end

  # The segment is let go whatever its file does, or the replay would stand
  # still at it. A file that stays is found again by the next run, and what it
  # holds is stored only once.
  defp forget(state, id, remove) do
    case List.keytake(state.closed, id, 0) do
      {{^id, segment}, closed} ->
        with {:error, reason} when reason != :enoent <- remove.(segment.path) do
          Logger.error("[RecordingSpool] could not remove #{segment.path}: #{inspect(reason)}")
        end

        Enum.each(segment.tenants, fn {tenant, bytes} ->
          add(state.shared, tenant, 0, -bytes)
        end)

        :atomics.sub(state.shared.counters, @rows, segment.rows)
        :atomics.sub(state.shared.counters, @bytes, Segment.header_bytes())
        {:reply, :ok, %{state | closed: closed}}

      nil ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info(:tick, state), do: {:noreply, state |> sync() |> check_disk() |> adopt()}

  def handle_info(message, state) do
    Logger.warning("[RecordingSpool] unexpected message ignored: #{inspect(message, limit: 20)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    state = close(state)
    leave(state.dir)
    :ok
  end

  # Says that nobody writes to it any more; the directory goes when it is empty.
  defp leave(dir) do
    with {:error, reason} when reason != :enoent <- File.rm(alive_path(dir)),
         do: log_error({:error, reason}, "remove", alive_path(dir))

    with {:error, reason} when reason not in [:enoent, :eexist, :enotempty] <- File.rmdir(dir),
         do: log_error({:error, reason}, "remove", dir)
  end

  # -- the segment being written -----------------------------------------------

  defp ensure_open(%{open: %{}} = state), do: {:ok, state}

  defp ensure_open(state) do
    with [master | _] <- state.shared.config.keys.(),
         {header, segment} = Segment.new(master, state.run_id),
         :ok <- make_dir(state.dir),
         id = segment_id(),
         path = Path.join(state.dir, id <> @extension),
         {:ok, device} <- create(path, header) do
      open = %{
        id: id,
        path: path,
        device: device,
        bytes: byte_size(header),
        rows: 0,
        tenants: %{}
      }

      :atomics.add(state.shared.counters, @bytes, byte_size(header))
      :ets.insert(state.shared.table, {:current, {id, segment, :atomics.new(1, signed: false)}})
      {:ok, %{state | open: open}}
    else
      [] -> {:error, :no_key, state}
      {:error, reason} -> {:error, reason, write_failed(state, reason)}
    end
  end

  # A file without its header would count as a segment nobody can read.
  defp create(path, header) do
    with {:ok, device} <- :file.open(path, [:write, :raw, :binary, :exclusive]) do
      with :ok <- File.chmod(path, 0o600),
           :ok <- :file.write(device, header) do
        {:ok, device}
      else
        {:error, reason} ->
          log_error(:file.close(device), "close", path)
          log_error(File.rm(path), "remove", path)
          {:error, reason}
      end
    end
  end

  # Sorts by time; the random part keeps the names of two instances apart.
  defp segment_id do
    time = :microsecond |> System.os_time() |> Integer.to_string() |> String.pad_leading(17, "0")
    time <> "-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  end

  # Marked as written to before anything is in it.
  defp make_dir(dir) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         do: File.touch(alive_path(dir))
  end

  # A write that failed half way is taken back, so that the next frame begins
  # where a reader looks for it.
  defp write_frame(open, frame) do
    with {:error, reason} <- :file.write(open.device, frame) do
      with {:ok, _offset} <- :file.position(open.device, open.bytes),
           :ok <- :file.truncate(open.device) do
        {:error, reason}
      else
        {:error, _truncate_reason} -> {:error, reason}
      end
    end
  end

  # The segment is closed too: if its end could not be taken back, nothing
  # may be written after it.
  defp write_failed(state, reason) do
    Logger.error(
      "[RecordingSpool] could not write to #{state.dir}: #{inspect(reason)}; the spool counts " <>
        "as full for #{div(@write_retry_ms, 1_000)} s"
    )

    state = close(%{state | write_failed_at: now_ms()})
    block(state, :write_failed)
    state
  end

  defp count(segment, tenant, rows, bytes) do
    %{
      segment
      | bytes: segment.bytes + bytes,
        rows: segment.rows + rows,
        tenants: Map.update(segment.tenants, tenant, bytes, &(&1 + bytes))
    }
  end

  defp close(%{open: nil} = state), do: state

  defp close(%{open: open} = state) do
    :ets.delete(state.shared.table, :current)
    log_error(:file.datasync(open.device), "flush", open.path)
    log_error(:file.close(open.device), "close", open.path)
    state = %{state | open: nil, dirty?: false}

    if open.rows == 0 and open.tenants == %{} do
      :atomics.sub(state.shared.counters, @bytes, open.bytes)
      log_error(File.rm(open.path), "remove", open.path)
      state
    else
      closed = %{path: open.path, rows: open.rows, tenants: open.tenants, this_run?: true}
      %{state | closed: state.closed ++ [{open.id, closed}]}
    end
  end

  defp sync(%{dirty?: true} = state) do
    log_error(:file.datasync(state.open.device), "flush", state.open.path)
    %{state | dirty?: false}
  end

  defp sync(state), do: state

  defp log_error(:ok, _what, _path), do: :ok

  defp log_error({:error, reason}, what, path),
    do: Logger.error("[RecordingSpool] could not #{what} #{path}: #{inspect(reason)}")

  # -- segments of earlier runs and of other instances -------------------------

  defp found(path, state) do
    case Segment.summarize(path) do
      {:ok, frames} ->
        empty = %{bytes: 0, rows: 0, tenants: %{}}
        sums = Enum.reduce(frames, empty, &count(&2, &1.tenant, &1.rows, &1.bytes))

        Enum.each(sums.tenants, fn {tenant, bytes} -> add(state.shared, tenant, 0, bytes) end)
        :atomics.add(state.shared.counters, @rows, sums.rows)
        :atomics.add(state.shared.counters, @bytes, Segment.header_bytes())

        Logger.info(
          "[RecordingSpool] found #{path} with #{sums.rows} rows of an earlier run to store"
        )

        segment = %{path: path, rows: sums.rows, tenants: sums.tenants, this_run?: false}
        id = Path.basename(path, @extension)
        %{state | closed: List.keysort([{id, segment} | state.closed], 0)}

      {:error, reason} ->
        Logger.error("[RecordingSpool] could not read #{path}: #{inspect(reason)}; left as it is")
        state
    end
  end

  defp adopt(state) do
    now = now_ms()

    if state.adopted_at == nil or now - state.adopted_at >= @adopt_ms do
      others =
        for dir <- state.root |> Path.join("*") |> Path.wildcard(),
            dir != state.dir and File.dir?(dir),
            # No node's recordings: what the nodes decided while the database was away.
            Path.basename(dir) != SealedTerm.directory(),
            do: dir

      state = %{state | adopted_at: now, seen: Map.take(state.seen, others)}
      Enum.reduce(others, state, &adopt_from/2)
    else
      state
    end
  end

  defp adopt_from(dir, state) do
    {gone?, state} = gone?(dir, state)

    if gone? do
      state =
        dir
        |> Path.join("*" <> @extension)
        |> Path.wildcard()
        |> Enum.reduce(state, &take_over(&1, dir, &2))

      if elem(gone?(dir, state), 0), do: leave(dir)
      state
    else
      state
    end
  end

  # Asked again before each file: its writer may only have been slow.
  defp take_over(path, dir, state) do
    target = Path.join(state.dir, Path.basename(path))

    with {true, state} <- gone?(dir, state),
         :ok <- make_dir(state.dir),
         :ok <- File.rename(path, target) do
      Logger.warning("[RecordingSpool] took over #{path}, which nobody writes to any more")
      found(target, state)
    else
      {false, state} ->
        state

      {:error, reason} ->
        # Another node may have been first.
        Logger.warning("[RecordingSpool] did not take over #{path}: #{inspect(reason)}")
        state
    end
  end

  # Whether nobody writes to the directory any more (moduledoc). The age of an
  # earlier run's `alive` file is measured here, by this node's own clock,
  # from when it was first seen with its time.
  defp gone?(dir, state) do
    own? = dir |> Path.basename() |> String.starts_with?(state.instance <> ".")

    case File.stat(alive_path(dir), time: :posix) do
      {:ok, %{mtime: mtime}} when own? ->
        now = now_ms()

        since =
          case state.seen do
            %{^dir => {^mtime, since}} -> since
            _new -> now
          end

        state = put_in(state.seen[dir], {mtime, since})
        {now - since >= state.silent_ms or stale?(mtime), state}

      {:ok, %{mtime: mtime}} ->
        {stale?(mtime), state}

      {:error, :enoent} when own? ->
        {true, state}

      {:error, _none} ->
        case File.stat(dir, time: :posix) do
          {:ok, %{mtime: mtime}} -> {stale?(mtime), state}
          {:error, _gone} -> {false, state}
        end
    end
  end

  defp stale?(mtime), do: System.os_time(:second) - mtime > @stale_after_s

  defp alive_path(dir), do: Path.join(dir, "alive")

  # A file name for an instance id; the hash keeps two apart whose other
  # characters are replaced alike.
  defp directory_name(instance_id) do
    hash =
      :sha256 |> :crypto.hash(instance_id) |> binary_part(0, 4) |> Base.encode16(case: :lower)

    String.replace(instance_id, ~r/[^A-Za-z0-9_@-]/, "_") <> "-" <> hash
  end

  # -- room --------------------------------------------------------------------

  defp add(shared, tenant, rows, bytes) do
    :ets.update_counter(shared.table, {:tenant, tenant}, bytes, {{:tenant, tenant}, 0})
    :atomics.add(shared.counters, @rows, rows)
    :atomics.add(shared.counters, @bytes, bytes)
  end

  defp check_disk(state) do
    now = now_ms()

    if state.disk_checked_at == nil or now - state.disk_checked_at >= @disk_ms do
      touch_alive(state)
      block(state, reason_to_block(state, now))
      %{state | disk_checked_at: now}
    else
      state
    end
  end

  defp touch_alive(state) do
    if File.dir?(state.dir), do: log_error(File.touch(alive_path(state.dir)), "touch", state.dir)
  end

  defp reason_to_block(state, now) do
    cond do
      state.write_failed_at != nil and now - state.write_failed_at < @write_retry_ms ->
        :write_failed

      disk_low?(state) ->
        :disk_low

      true ->
        nil
    end
  end

  # Not asked while the mode is off and nothing is on disk.
  defp disk_low?(state) do
    floor = state.min_free_bytes.()

    if floor > 0 and state.shared.config.enabled?.() do
      case state.free_bytes.() do
        {:ok, bytes} ->
          bytes < floor

        {:error, reason} ->
          Logger.warning("[RecordingSpool] free disk space unknown: #{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp block(state, reason) do
    previous = :atomics.exchange(state.shared.counters, @blocked, @codes[reason])

    if reason == :disk_low and @reasons[previous] != :disk_low do
      Logger.error(
        "[RecordingSpool] the disk of #{state.root} has less free space than is to be kept; " <>
          "no more recordings are spooled"
      )
    end
  end

  # Kibibytes, for the file system the directory is on or will be on.
  defp free_bytes(dir) do
    with :ok <- File.mkdir_p(dir),
         [{_id, _total_kib, available_kib, _capacity} | _] when is_integer(available_kib) <-
           :disksup.get_disk_info(String.to_charlist(dir)) do
      {:ok, available_kib * 1024}
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
