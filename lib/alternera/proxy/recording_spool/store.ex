defmodule Alternera.Proxy.RecordingSpool.Store do
  @moduledoc """
  Puts what a spool segment holds into the database: the work of
  `RecordingSpool.Replayer`, which says when.

  An entry of a frame is

    * `{:rows, table, rows}`: rows to insert, as the buffer that spooled them
      would have;
    * `{:connection_changes, table, entries}`: changes to connections whose
      rows were written before them (`ConnectionBuffer.store_changes/2`).

  Everything can be stored twice: a row's id is its own from when it was
  made, and a change sets what it set before. So a batch whose answer was
  lost, or a segment begun again after a restart, does no harm.

  ## What is left out

  A row past its tenant's retention, whose partition has been dropped, and
  every row of a tenant that was deleted. A row the database refuses for what
  it holds is quarantined as it would have been from memory
  (`RecordingRetry`). Each is counted. So is one that fails with an error
  nobody knows on the last of the replayer's tries (`frame/3`).
  """

  require Logger

  alias Alternera.Accounts.Tenant
  alias Alternera.Partition.Period
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.ConnectionBuffer
  alias Alternera.Proxy.RecordingRetry
  alias Alternera.Proxy.RecordingSpool

  @retention %{
    "http_exchanges" => :http_exchanges_retention,
    "websocket_sessions" => :websocket_sessions_retention,
    "websocket_messages" => :websocket_sessions_retention,
    "pipeline_executions" => :pipeline_executions_retention,
    "test_executions" => :test_executions_retention,
    "inbound_connections" => :inbound_connections_retention,
    "outbound_connections" => :outbound_connections_retention
  }
  @connections ["inbound_connections", "outbound_connections"]
  @tenant_ttl_ms 60_000
  @copy_min_rows 20
  @statement_rows 500

  @type counts :: %{
          stored: non_neg_integer(),
          expired: non_neg_integer(),
          refused: non_neg_integer()
        }
  @typedoc "The tenants read so far, by their raw id."
  @type tenants :: %{binary() => {map() | nil, integer()}}

  @spec none() :: counts()
  def none, do: %{stored: 0, expired: 0, refused: 0}

  @doc """
  Stores a frame. An error means the database did not take it, for a reason
  that has nothing to do with the rows: the frame is to be stored again.

  `last_try?` is for a frame that keeps failing with an error that is not
  known to be the server's (`outage?/1`): its rows are then tried one by one,
  and those that fail again are left out, so that they do not stop the ones
  behind them.
  """
  @spec frame(map(), tenants(), boolean()) ::
          {:ok, counts(), tenants()} | {:error, Exception.t() | term(), tenants()}
  def frame(%{tenant: tenant_id} = frame, tenants, last_try? \\ false) do
    case store(frame, tenant(tenants, tenant_id, last_try?), last_try?) do
      {:ok, counts, tenants} ->
        ConnectionBuffer.stored(connection_ids(frame.entries))
        {:ok, counts, tenants}

      {:error, error} ->
        {:error, error, tenants}

      {:error, _error, _tenants} = error ->
        error
    end
  end

  defp store(frame, {:ok, nil, tenants}, _last_try?),
    do: {:ok, %{none() | expired: frame.rows}, tenants}

  defp store(frame, {:ok, tenant, tenants}, last_try?) do
    case entries(frame.entries, {tenant, last_try?}, none()) do
      {:ok, counts} -> {:ok, counts, tenants}
      {:error, error} -> {:error, error, tenants}
    end
  end

  defp store(_frame, {:error, _error} = error, _last_try?), do: error

  # Once for each time `ConnectionBuffer` marked it as being on disk.
  defp connection_ids(entries) do
    Enum.flat_map(entries, fn
      {:rows, table, rows} when table in @connections -> Enum.map(rows, & &1.id)
      {:connection_changes, _table, changes} -> Enum.map(changes, &elem(&1, 0))
      _other -> []
    end)
  end

  @doc """
  Whether the error is known to be the database server's state. Any other may
  come from the rows, and says nothing about the server.
  """
  @spec outage?(term()) :: boolean()
  def outage?(%{__exception__: true, errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &outage?(Map.get(&1, :error) || &1))

  def outage?(%{__exception__: true} = error), do: RecordingRetry.known_transient?(error)
  # What a process exited with: a pool that is gone.
  def outage?(_reason), do: true

  @doc """
  Stores at most `max` rows of the frame, to learn whether the database takes
  a batch of that size (`DatabaseHealth`). Only `outage?/1` is an error.
  """
  @spec trial(map(), pos_integer(), tenants()) :: :ok | {:error, term()}
  def trial(frame, max, tenants) do
    first =
      Enum.find_value(frame.entries, [], fn
        {:rows, table, rows} -> [{:rows, table, Enum.take(rows, max)}]
        _changes -> nil
      end)

    frame = %{frame | entries: first, rows: min(frame.rows, max)}

    case store(frame, tenant(tenants, frame.tenant, false), false) do
      {:ok, _counts, _tenants} -> :ok
      {:error, error, _tenants} -> if outage?(error), do: {:error, error}, else: :ok
      {:error, error} -> if outage?(error), do: {:error, error}, else: :ok
    end
  end

  defp entries([], _how, counts), do: {:ok, counts}

  defp entries([entry | rest], how, counts) do
    with {:ok, more} <- entry(entry, how),
         do: entries(rest, how, Map.merge(counts, more, fn _key, a, b -> a + b end))
  end

  defp entry({:rows, table, rows}, {tenant, last_try?}) do
    {kept, expired} = Enum.split_with(rows, &kept?(&1, table, tenant))

    with {:ok, counts} <-
           kept |> Enum.chunk_every(@statement_rows) |> insert(table, last_try?, none()),
         do: {:ok, %{counts | expired: length(expired)}}
  end

  defp entry({:connection_changes, table, changes}, {_tenant, last_try?}) do
    case ConnectionBuffer.store_changes(table, changes, last_try?) do
      :ok -> {:ok, %{none() | stored: length(changes)}}
      {:error, _error} = error -> error
    end
  end

  # Written by another version of this code.
  defp entry(other, _how) do
    Logger.error("[RecordingSpool] unknown entry left out: #{inspect(other, limit: 5)}")
    {:ok, %{none() | refused: 1}}
  end

  defp insert([], _table, _last_try?, counts), do: {:ok, counts}

  defp insert([rows | rest], table, last_try?, counts) do
    case RecordingRetry.insert_classified(table, rows, copy_min_rows: @copy_min_rows) do
      {:ok, _inserted} ->
        insert(rest, table, last_try?, %{counts | stored: counts.stored + length(rows)})

      {:error, class, error} ->
        with {:ok, refused} <- salvage(class, table, rows, error, last_try?) do
          counts = %{
            counts
            | stored: counts.stored + length(rows) - refused,
              refused: counts.refused + refused
          }

          insert(rest, table, last_try?, counts)
        end
    end
  end

  # The bad rows one by one. One that meets a database that has gone away is
  # neither stored nor refused, and then the frame is stored again.
  defp salvage(class, table, rows, error, last_try?) do
    if class == :poison or (last_try? and not outage?(error)),
      do: one_by_one(class, table, rows, error, last_try?),
      else: {:error, error}
  end

  defp one_by_one(class, table, rows, error, last_try?) do
    refused = :counters.new(1, [])

    ctx = %{
      table: table,
      log_prefix: "[RecordingSpool]",
      insert: &RecordingRetry.insert_classified/2,
      durable: fn _id -> :ok end,
      discard: fn _id -> :counters.add(refused, 1, 1) end
    }

    Logger.warning(
      "[RecordingSpool] #{length(rows)} rows for #{table} were not taken together " <>
        "(#{class}: #{Exception.message(error)}) and are stored one by one"
    )

    last = if last_try?, do: MapSet.new(rows, & &1.id), else: MapSet.new()

    stored =
      rows |> Enum.map(&{&1.id, &1, nil}) |> RecordingRetry.salvage_row_by_row(ctx, last)

    refused = :counters.get(refused, 1)
    if stored + refused == length(rows), do: {:ok, refused}, else: {:error, error}
  end

  # -- retention ---------------------------------------------------------------

  # By the row's whole period, as the partition is dropped.
  defp kept?(_row, _table, :unknown), do: true

  defp kept?(row, table, tenant) do
    with field when field != nil <- @retention[table],
         retention when retention > 0 <- Tenant.effective_retention(tenant, field),
         {:ok, made_at} <- made_at(row.id) do
      interval = Tenant.effective_partition_interval(tenant)
      not (interval |> Period.from_datetime(made_at) |> Period.expired?(retention, interval))
    else
      _kept_forever_or_unknown -> true
    end
  end

  defp made_at(<<_::128>> = id), do: id |> Ecto.UUID.load!() |> UUIDv7.to_datetime()
  defp made_at(id), do: UUIDv7.to_datetime(id)

  # nil for a tenant that is gone. On the last try one that cannot be read keeps
  # its rows.
  defp tenant(tenants, id, last_try?) do
    now = System.monotonic_time(:millisecond)
    unknown = RecordingSpool.no_tenant()

    case tenants do
      _any when id == unknown ->
        {:ok, :unknown, tenants}

      %{^id => {tenant, read_at}} when now - read_at < @tenant_ttl_ms ->
        {:ok, tenant, tenants}

      _unread ->
        case read_tenant(Ecto.UUID.load!(id)) do
          {:ok, tenant} ->
            {:ok, tenant, Map.put(tenants, id, {tenant, now})}

          {:error, error} ->
            if last_try? and not outage?(error),
              do: {:ok, :unknown, tenants},
              else: {:error, error}
        end
    end
  end

  defp read_tenant(id) do
    with {:error, error} <-
           Ash.get(Tenant, id, authorize?: false, not_found_error?: false) do
      Logger.warning("[RecordingSpool] tenant #{id} could not be read: #{inspect(error)}")
      {:error, error}
    end
  rescue
    error ->
      Logger.warning("[RecordingSpool] tenant #{id} could not be read: #{inspect(error)}")
      {:error, error}
  catch
    :exit, reason ->
      Logger.warning("[RecordingSpool] tenant #{id} could not be read: #{inspect(reason)}")
      {:error, reason}
  end
end
