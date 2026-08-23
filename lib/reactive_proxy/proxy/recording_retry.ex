defmodule ReactiveProxy.Proxy.RecordingRetry do
  @moduledoc """
  Shared insert-failure classification and salvage for the recording buffers
  (`ExchangeBuffer`, `WebSocketMessageBuffer`, `WebSocketSessionBuffer`,
  `TestExecutionBuffer`).

  Recording rows are never silently deleted (docs/WS_RECORDER_DROP_RETHINK.md):

    * `:retriable` — transient failures (connection loss, deadlock, resource
      exhaustion): rows stay in the buffer table and are retried on the next
      flush/retry tick.
    * `:poison` — the server rejected the DATA (constraint/encoding errors), so
      retrying identical bytes can never succeed. Poison rows are quarantined
      loudly (error log with row id + a per-buffer telemetry event) after a
      row-by-row salvage pass, so one bad row never takes its batchmates down
      with it. Quarantine is the only removal path and it is never silent.
    * **Retry is bounded.** A row that keeps failing with a "transient" error
      for longer than `max_age_ms/0` has exhausted its retry budget: the
      buffer salvages the batch row-by-row and quarantines — loudly, with its
      own log line and telemetry — every overdue row that fails again. This
      is the backstop for an exception the classifier does not know, so a
      misclassified poison row can never pin a batch forever
      (CONFORMANCE_FINDINGS.md F8: a `\x85` header name did exactly that,
      once a second, until restart). A database that is merely down keeps its
      rows: salvage re-inserts each one, and only rows that STILL fail after
      the window are quarantined.

  All inserts go through `insert_classified/2`, which adds
  `on_conflict: :nothing`: recording rows carry client-generated UUID primary
  keys, so retrying an already-landed row is a no-op instead of a
  unique_violation — replay after a crash or partial flush is idempotent.
  """

  require Logger

  alias ReactiveProxy.TrafficRepo

  @type classification :: :retriable | :poison

  @default_max_age_ms 10 * 60 * 1_000

  @doc """
  How long a row may keep failing with a transient error before its next
  failure quarantines it. `config :reactive_proxy, :recording_retry,
  max_age_ms: …` — one policy for every recording buffer.
  """
  @spec max_age_ms() :: pos_integer()
  def max_age_ms do
    Application.get_env(:reactive_proxy, :recording_retry, [])
    |> Keyword.get(:max_age_ms, @default_max_age_ms)
  end

  @doc """
  True when a row buffered at `buffered_at_ms` (monotonic milliseconds, the
  timestamp every buffer stores with the row) has been waiting for
  `max_age_ms` or longer at `now_ms`.
  """
  @spec retry_exhausted?(integer(), non_neg_integer(), integer()) :: boolean()
  def retry_exhausted?(buffered_at_ms, max_age_ms, now_ms),
    do: now_ms - buffered_at_ms >= max_age_ms

  @doc """
  The ids in `batch` (`[{id, buffered_at_ms}]`) whose retry budget is spent.
  """
  @spec overdue_ids([{term(), integer()}], non_neg_integer(), integer()) :: [term()]
  def overdue_ids(batch, max_age_ms, now_ms \\ System.monotonic_time(:millisecond)) do
    for {id, buffered_at} <- batch, retry_exhausted?(buffered_at, max_age_ms, now_ms), do: id
  end

  @doc """
  Bulk insert with error classification. Returns `{:ok, count}` or
  `{:error, :retriable | :poison, exception}`. Never raises.
  """
  @spec insert_classified(String.t(), [map()]) ::
          {:ok, non_neg_integer()} | {:error, classification(), Exception.t()}
  def insert_classified(pg_table, db_records) do
    {count, _} = TrafficRepo.insert_all(pg_table, db_records, on_conflict: :nothing)
    {:ok, count}
  rescue
    e -> {:error, classify(e), e}
  catch
    :exit, reason ->
      {:error, :retriable, %RuntimeError{message: "insert exited: #{inspect(reason)}"}}
  end

  @doc """
  Classify an insert exception as `:retriable` or `:poison`.

  SQLSTATE classes 08 (connection exception), 40 (transaction rollback —
  serialization failure/deadlock), 53 (insufficient resources), 57 (operator
  intervention, e.g. shutdown), 58 (system error) and XX (internal error) are
  transient. Anything else the server said about our data — constraint
  violations, encoding errors — is permanent: identical bytes will fail
  identically forever.

  Encode errors are raised CLIENT-side, before the server sees the row:
  `Jason.EncodeError` from the jsonb extension (a header name that is not
  UTF-8 headed for a `jsonb` column) and `DBConnection.EncodeError` from a
  type extension. They carry no SQLSTATE and the bytes are the same on
  every retry, so they are poison. Measured 2026-08-22
  (CONFORMANCE_FINDINGS.md F8): a `\x85` in a header name made
  `ExchangeBuffer` retry the same batch once a second, forever.

  Unknown exception types default to `:retriable`: keeping a row too long is
  recoverable, deleting it is not.
  """
  @spec classify(Exception.t()) :: classification()
  def classify(%DBConnection.ConnectionError{}), do: :retriable
  def classify(%DBConnection.EncodeError{}), do: :poison
  # The jsonb extension runs the JSON encoder client-side; a map key or value
  # that is not valid UTF-8 raises here, not at the server.
  def classify(%Jason.EncodeError{}), do: :poison

  def classify(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2)>> <> _}})
      when class in ~w(08 40 53 57 58 XX),
      do: :retriable

  def classify(%Postgrex.Error{postgres: %{}}), do: :poison
  def classify(_), do: :retriable

  @doc """
  Row-by-row salvage after a poison batch failure: inserts each row
  individually so the good rows land and only genuinely poison rows are
  quarantined.

  `rows` is `[{id, db_record}]`. `callbacks.durable` runs for every row that
  is now durable (inserted, or already present via `on_conflict: :nothing`);
  `callbacks.quarantine` runs for every poison row (after it has been
  logged). Rows that hit a transient error are left in the buffer table for
  the next retry tick — UNLESS `opts[:exhausted?]` says the row's retry
  budget is spent, in which case it is quarantined too, under its own log
  line and `callbacks.exhausted` (falling back to `callbacks.quarantine`).

  `opts[:insert]` replaces the insert function (tests).

  Returns `%{durable: n, retriable: n, quarantined: n, exhausted: n}`.
  """
  @spec salvage_row_by_row(
          String.t(),
          [{term(), map()}],
          String.t(),
          %{
            required(:durable) => (term() -> any()),
            required(:quarantine) => (term(), Exception.t() -> any()),
            optional(:exhausted) => (term(), Exception.t() -> any())
          },
          keyword()
        ) :: %{
          durable: non_neg_integer(),
          retriable: non_neg_integer(),
          quarantined: non_neg_integer(),
          exhausted: non_neg_integer()
        }
  def salvage_row_by_row(pg_table, rows, log_prefix, callbacks, opts \\ []) do
    insert = Keyword.get(opts, :insert, &insert_classified/2)
    exhausted? = Keyword.get(opts, :exhausted?, fn _id -> false end)
    on_exhausted = Map.get(callbacks, :exhausted, callbacks.quarantine)
    acc0 = %{durable: 0, retriable: 0, quarantined: 0, exhausted: 0}

    Enum.reduce(rows, acc0, fn {id, db_record}, acc ->
      case insert.(pg_table, [db_record]) do
        {:ok, _} ->
          callbacks.durable.(id)
          %{acc | durable: acc.durable + 1}

        {:error, :retriable, e} ->
          if exhausted?.(id) do
            Logger.error(
              "#{log_prefix} QUARANTINED row #{format_id(id)} — it kept failing with a " <>
                "\"transient\" error for longer than the #{max_age_ms()}ms retry window " <>
                "and will NOT be recorded: #{Exception.message(e)}"
            )

            on_exhausted.(id, e)
            %{acc | exhausted: acc.exhausted + 1}
          else
            Logger.warning(
              "#{log_prefix} row #{format_id(id)} hit a transient error during salvage, " <>
                "keeping for retry: #{Exception.message(e)}"
            )

            %{acc | retriable: acc.retriable + 1}
          end

        {:error, :poison, e} ->
          Logger.error(
            "#{log_prefix} QUARANTINED poison row #{format_id(id)} — the database " <>
              "rejected it permanently and it will NOT be recorded: #{Exception.message(e)}"
          )

          callbacks.quarantine.(id, e)
          %{acc | quarantined: acc.quarantined + 1}
      end
    end)
  end

  defp format_id(<<_::128>> = uuid), do: Ecto.UUID.cast!(uuid)
  defp format_id(id), do: inspect(id)
end
