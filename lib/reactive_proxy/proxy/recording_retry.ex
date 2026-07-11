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

  All inserts go through `insert_classified/2`, which adds
  `on_conflict: :nothing`: recording rows carry client-generated UUID primary
  keys, so retrying an already-landed row is a no-op instead of a
  unique_violation — replay after a crash or partial flush is idempotent.
  """

  require Logger

  alias ReactiveProxy.TrafficRepo

  @type classification :: :retriable | :poison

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

  Unknown exception types default to `:retriable`: keeping a row too long is
  recoverable, deleting it is not.
  """
  @spec classify(Exception.t()) :: classification()
  def classify(%DBConnection.ConnectionError{}), do: :retriable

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
  the next retry tick.

  Returns `%{durable: n, retriable: n, quarantined: n}`.
  """
  @spec salvage_row_by_row(String.t(), [{term(), map()}], String.t(), %{
          durable: (term() -> any()),
          quarantine: (term(), Exception.t() -> any())
        }) :: %{
          durable: non_neg_integer(),
          retriable: non_neg_integer(),
          quarantined: non_neg_integer()
        }
  def salvage_row_by_row(pg_table, rows, log_prefix, callbacks) do
    Enum.reduce(rows, %{durable: 0, retriable: 0, quarantined: 0}, fn {id, db_record}, acc ->
      case insert_classified(pg_table, [db_record]) do
        {:ok, _} ->
          callbacks.durable.(id)
          %{acc | durable: acc.durable + 1}

        {:error, :retriable, e} ->
          Logger.warning(
            "#{log_prefix} row #{format_id(id)} hit a transient error during salvage, " <>
              "keeping for retry: #{Exception.message(e)}"
          )

          %{acc | retriable: acc.retriable + 1}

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
