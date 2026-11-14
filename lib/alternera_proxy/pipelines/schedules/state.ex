defmodule AlterneraProxy.Pipelines.Schedules.State do
  @moduledoc """
  Writes a schedule's counters and last runs to its
  `Pipelines.ScheduleState` row.

  A runner gathers its runs' results and skips in memory and writes them
  with `flush/4` at most every `flush_every_ms/0`. The write adds to the
  counters and puts the new runs in front of `last_runs`, keeping
  `history_size/0`, in one statement, so that two nodes running a spread
  schedule never lose each other's counts.

  `failures_in_row` is the runner's own count, written as it stands: under
  `spread` it is the last writer's.

  A consume schedule's counters add the same way; its `last_received_at`
  and its last consumer error take the newer of the two writes, so a slow
  node's flush never puts an older one back.
  """

  require Logger

  alias AlterneraProxy.Repo

  @flush_every_ms 2_000
  @history 50
  @error_bytes 500
  @consumer_counters [
    :received,
    :acked,
    :retried,
    :rejected,
    :settle_failed,
    :polls,
    :empty_polls
  ]

  @doc "How often a runner writes what its runs did."
  @spec flush_every_ms() :: pos_integer()
  def flush_every_ms, do: @flush_every_ms

  @doc "How many of the last runs the state keeps."
  @spec history_size() :: pos_integer()
  def history_size, do: @history

  @typedoc "What a runner gathered since its last write."
  @type pending :: %{
          started: non_neg_integer(),
          done: non_neg_integer(),
          empty: non_neg_integer(),
          failed: non_neg_integer(),
          skipped: non_neg_integer(),
          received: non_neg_integer(),
          acked: non_neg_integer(),
          retried: non_neg_integer(),
          rejected: non_neg_integer(),
          settle_failed: non_neg_integer(),
          polls: non_neg_integer(),
          empty_polls: non_neg_integer(),
          last_received_at: DateTime.t() | nil,
          consumer_error: {String.t(), DateTime.t()} | nil,
          runs: [map()]
        }

  @doc "Nothing gathered yet."
  @spec empty() :: pending()
  def empty do
    %{started: 0, done: 0, empty: 0, failed: 0, skipped: 0, runs: []}
    |> Map.merge(Map.new(@consumer_counters, &{&1, 0}))
    |> Map.merge(%{last_received_at: nil, consumer_error: nil})
  end

  @doc "Whether `pending` holds anything to write."
  @spec empty?(pending()) :: boolean()
  def empty?(pending), do: pending == empty()

  @doc "`pending` with a run's result added, newest first."
  @spec add_run(pending(), map()) :: pending()
  def add_run(pending, %{outcome: outcome} = result) do
    run = %{
      "at" => DateTime.to_iso8601(result.at),
      "outcome" => Atom.to_string(outcome),
      "duration_ms" => result.duration_ms,
      "error" => result.error,
      "exchange_id" => result.exchange_id
    }

    # A consumer's run says which message it ran and what became of it.
    run =
      Map.merge(
        run,
        for(
          key <- [:message_id, :receive_count, :verdict],
          Map.has_key?(result, key),
          into: %{},
          do: {Atom.to_string(key), text(Map.fetch!(result, key))}
        )
      )

    pending
    |> Map.update!(outcome, &(&1 + 1))
    |> Map.update!(:runs, &Enum.take([run | &1], @history))
  end

  @doc "`pending` with a started run counted."
  @spec add_started(pending()) :: pending()
  def add_started(pending), do: Map.update!(pending, :started, &(&1 + 1))

  @doc "`pending` with a skipped run counted."
  @spec add_skipped(pending()) :: pending()
  def add_skipped(pending), do: Map.update!(pending, :skipped, &(&1 + 1))

  defp text(value) when is_atom(value) and not is_nil(value) and not is_boolean(value),
    do: Atom.to_string(value)

  defp text(value), do: value

  @doc """
  `pending` with a consumer's poll counted: `count` messages received at
  `at`, an empty poll when none.
  """
  @spec add_poll(pending(), non_neg_integer(), DateTime.t()) :: pending()
  def add_poll(pending, 0, _at),
    do: pending |> Map.update!(:polls, &(&1 + 1)) |> Map.update!(:empty_polls, &(&1 + 1))

  def add_poll(pending, count, at) when is_integer(count) and count > 0 do
    pending
    |> Map.update!(:polls, &(&1 + 1))
    |> Map.update!(:received, &(&1 + count))
    |> Map.put(:last_received_at, at)
  end

  @doc """
  `pending` with `count` messages settled as `kind`: `:acked`, `:retried`,
  `:rejected`, or `:settle_failed` when the source could not settle them.
  """
  @spec add_settled(pending(), :acked | :retried | :rejected | :settle_failed, non_neg_integer()) ::
          pending()
  def add_settled(pending, kind, count)
      when kind in [:acked, :retried, :rejected, :settle_failed] and is_integer(count),
      do: Map.update!(pending, kind, &(&1 + count))

  @doc """
  `pending` with a consumer's error that was not a run's (an open, a
  receive, a settle), at `at`; its text is cut at #{@error_bytes} bytes.
  """
  @spec add_consumer_error(pending(), String.t(), DateTime.t()) :: pending()
  def add_consumer_error(pending, message, at) when is_binary(message),
    do: Map.put(pending, :consumer_error, {cut(message), at})

  defp cut(text) when byte_size(text) <= @error_bytes, do: text

  defp cut(text) do
    text
    |> binary_part(0, @error_bytes)
    |> String.chunk(:valid)
    |> Enum.take_while(&String.valid?/1)
    |> Enum.join()
  end

  @doc """
  Writes `pending` for `schedule_id` of `tenant_id`, with `failures_in_row`.
  `:ok`, or `:error` (logged), in which case the caller keeps `pending`.
  """
  @spec flush(String.t(), String.t(), pending(), non_neg_integer()) :: :ok | :error
  def flush(schedule_id, tenant_id, pending, failures_in_row) do
    Repo.query!(
      """
      INSERT INTO pipeline_schedule_states
        (schedule_id, tenant_id, started, done, empty, failed, skipped, failures_in_row,
         last_runs, received, acked, retried, rejected, settle_failed, polls, empty_polls,
         last_received_at, last_consumer_error, last_consumer_error_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9::jsonb[], $10, $11, $12, $13, $14, $15, $16,
              $17, $18, $19, now())
      ON CONFLICT (schedule_id) DO UPDATE SET
        started = pipeline_schedule_states.started + EXCLUDED.started,
        done = pipeline_schedule_states.done + EXCLUDED.done,
        empty = pipeline_schedule_states.empty + EXCLUDED.empty,
        failed = pipeline_schedule_states.failed + EXCLUDED.failed,
        skipped = pipeline_schedule_states.skipped + EXCLUDED.skipped,
        failures_in_row = EXCLUDED.failures_in_row,
        last_runs = (EXCLUDED.last_runs || pipeline_schedule_states.last_runs)[1:#{@history}],
        received = pipeline_schedule_states.received + EXCLUDED.received,
        acked = pipeline_schedule_states.acked + EXCLUDED.acked,
        retried = pipeline_schedule_states.retried + EXCLUDED.retried,
        rejected = pipeline_schedule_states.rejected + EXCLUDED.rejected,
        settle_failed = pipeline_schedule_states.settle_failed + EXCLUDED.settle_failed,
        polls = pipeline_schedule_states.polls + EXCLUDED.polls,
        empty_polls = pipeline_schedule_states.empty_polls + EXCLUDED.empty_polls,
        last_received_at =
          GREATEST(pipeline_schedule_states.last_received_at, EXCLUDED.last_received_at),
        last_consumer_error =
          CASE WHEN EXCLUDED.last_consumer_error_at IS NOT NULL AND
                    (pipeline_schedule_states.last_consumer_error_at IS NULL OR
                     EXCLUDED.last_consumer_error_at > pipeline_schedule_states.last_consumer_error_at)
               THEN EXCLUDED.last_consumer_error
               ELSE pipeline_schedule_states.last_consumer_error END,
        last_consumer_error_at =
          GREATEST(pipeline_schedule_states.last_consumer_error_at,
                   EXCLUDED.last_consumer_error_at),
        updated_at = now()
      """,
      [
        Ecto.UUID.dump!(schedule_id),
        Ecto.UUID.dump!(tenant_id),
        pending.started,
        pending.done,
        pending.empty,
        pending.failed,
        pending.skipped,
        failures_in_row,
        pending.runs
      ] ++
        Enum.map(@consumer_counters, &Map.fetch!(pending, &1)) ++
        [pending.last_received_at | consumer_error(pending.consumer_error)]
    )

    :ok
  rescue
    error ->
      Logger.error(
        "[Schedules.State] Could not write schedule #{schedule_id}'s state: #{inspect(error)}"
      )

      :error
  end

  defp consumer_error({message, at}), do: [message, at]
  defp consumer_error(nil), do: [nil, nil]

  @doc """
  The failed runs in a row the state holds for `schedule_id`, where a new
  runner goes on counting from (a restart, a move to another node), so the
  notification still comes at `notify_after_failures`. 0 when there is no
  state yet, or when it cannot be read (logged).
  """
  @spec failures_in_row(String.t()) :: non_neg_integer()
  def failures_in_row(schedule_id) do
    case Repo.query(
           "SELECT failures_in_row FROM pipeline_schedule_states WHERE schedule_id = $1",
           [Ecto.UUID.dump!(schedule_id)]
         ) do
      {:ok, %{rows: [[n]]}} when is_integer(n) ->
        n

      {:ok, _none} ->
        0

      {:error, error} ->
        Logger.error(
          "[Schedules.State] Could not read schedule #{schedule_id}'s failures: #{inspect(error)}"
        )

        0
    end
  end
end
