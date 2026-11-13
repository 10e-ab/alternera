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
  """

  require Logger

  alias AlterneraProxy.Repo

  @flush_every_ms 2_000
  @history 50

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
          runs: [map()]
        }

  @doc "Nothing gathered yet."
  @spec empty() :: pending()
  def empty, do: %{started: 0, done: 0, empty: 0, failed: 0, skipped: 0, runs: []}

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
         last_runs, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9::jsonb[], now())
      ON CONFLICT (schedule_id) DO UPDATE SET
        started = pipeline_schedule_states.started + EXCLUDED.started,
        done = pipeline_schedule_states.done + EXCLUDED.done,
        empty = pipeline_schedule_states.empty + EXCLUDED.empty,
        failed = pipeline_schedule_states.failed + EXCLUDED.failed,
        skipped = pipeline_schedule_states.skipped + EXCLUDED.skipped,
        failures_in_row = EXCLUDED.failures_in_row,
        last_runs = (EXCLUDED.last_runs || pipeline_schedule_states.last_runs)[1:#{@history}],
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
      ]
    )

    :ok
  rescue
    error ->
      Logger.error(
        "[Schedules.State] Could not write schedule #{schedule_id}'s state: #{inspect(error)}"
      )

      :error
  end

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
