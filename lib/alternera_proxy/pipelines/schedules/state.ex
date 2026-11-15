defmodule AlterneraProxy.Pipelines.Schedules.State do
  @moduledoc """
  Writes a schedule's counters and last runs to its
  `Pipelines.ScheduleState` row.

  A runner gathers its runs' results and skips in memory and writes them
  with `flush/6` at most every `flush_every_ms/0`. The write adds to the
  counters and puts the new runs in front of `last_runs`, keeping
  `history_size/0`, in one statement, so that two nodes running a spread
  schedule never lose each other's counts.

  `failures_in_row` and `message_failures_in_row` are the runner's own
  counts, written as they stand: under `spread` they are the last writer's,
  which a new runner goes on from (`in_row/1`). Each node's are also kept
  under its name in `in_row_by_node`, until its runner stops (`leave/2`),
  so the Schedules tab shows the worst node's (`in_row_by_node/2`).

  Every write is announced on `topic/1` as
  `{:schedule_state_changed, tenant_id, schedule_id}`, so the pages that
  show the state read it again (the Schedules tab). A runner writes at most
  every `flush_every_ms/0` and only when something happened, so the
  announcements are as rare as the writes.

  A consume schedule's counters add the same way; its `last_received_at`,
  `last_polled_at` and its last consumer error take the newer of the two writes, so a slow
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

  @doc "The PubSub topic `tenant_id`'s state writes are announced on."
  @spec topic(String.t()) :: String.t()
  def topic(tenant_id), do: "pipeline_schedule_states:" <> tenant_id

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
          last_polled_at: DateTime.t() | nil,
          consumer_error: {String.t(), DateTime.t()} | nil,
          runs: [map()]
        }

  @doc "Nothing gathered yet."
  @spec empty() :: pending()
  def empty do
    %{started: 0, done: 0, empty: 0, failed: 0, skipped: 0, runs: []}
    |> Map.merge(Map.new(@consumer_counters, &{&1, 0}))
    |> Map.merge(%{last_received_at: nil, last_polled_at: nil, consumer_error: nil})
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
  `at`, an empty poll when none. Either way `at` is the last poll's time,
  which tells a consumer that polls an empty queue from one that stopped.
  """
  @spec add_poll(pending(), non_neg_integer(), DateTime.t()) :: pending()
  def add_poll(pending, 0, at) do
    pending
    |> Map.update!(:polls, &(&1 + 1))
    |> Map.update!(:empty_polls, &(&1 + 1))
    |> Map.put(:last_polled_at, at)
  end

  def add_poll(pending, count, at) when is_integer(count) and count > 0 do
    pending
    |> Map.update!(:polls, &(&1 + 1))
    |> Map.put(:last_polled_at, at)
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
  Writes `pending` for `schedule_id` of `tenant_id`, with `failures_in_row`
  and a consumer's `message_failures_in_row` (its retried messages in a
  row), both as the schedule's and as this node's (`in_row_by_node`), and
  announces the write on `topic/1`. `:ok`, or `:error` (logged), in which
  case the caller keeps `pending`.

  `consume?:` says whether `pending` was counted by a consumer: when the
  schedule's mode has since gone to or from consume (`reset/2` cleared
  its counts), an existing row is left as it is and `pending` is dropped,
  so a runner's last flush does not carry the old mode's counts into the
  new one. Without it the counts are added whatever the mode.
  """
  @spec flush(
          String.t(),
          String.t(),
          pending(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) :: :ok | :error
  def flush(schedule_id, tenant_id, pending, failures_in_row, message_failures_in_row, opts \\ []) do
    Repo.query!(
      """
      INSERT INTO pipeline_schedule_states
        (schedule_id, tenant_id, started, done, empty, failed, skipped, failures_in_row,
         last_runs, received, acked, retried, rejected, settle_failed, polls, empty_polls,
         last_received_at, last_consumer_error, last_consumer_error_at,
         message_failures_in_row, in_row_by_node, last_polled_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9::jsonb[], $10, $11, $12, $13, $14, $15, $16,
              $17, $18, $19, $20, jsonb_build_object($21::text, jsonb_build_array($8::bigint, $20::bigint)),
              $22, now())
      ON CONFLICT (schedule_id) DO UPDATE SET
        started = pipeline_schedule_states.started + EXCLUDED.started,
        done = pipeline_schedule_states.done + EXCLUDED.done,
        empty = pipeline_schedule_states.empty + EXCLUDED.empty,
        failed = pipeline_schedule_states.failed + EXCLUDED.failed,
        skipped = pipeline_schedule_states.skipped + EXCLUDED.skipped,
        failures_in_row = EXCLUDED.failures_in_row,
        message_failures_in_row = EXCLUDED.message_failures_in_row,
        in_row_by_node = pipeline_schedule_states.in_row_by_node || EXCLUDED.in_row_by_node,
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
        last_polled_at =
          GREATEST(pipeline_schedule_states.last_polled_at, EXCLUDED.last_polled_at),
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
      WHERE $23::boolean IS NULL OR EXISTS (
        SELECT 1 FROM pipeline_schedules AS s
        WHERE s.id = $1 AND (s.mode = 'consume') = $23::boolean)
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
        [pending.last_received_at | consumer_error(pending.consumer_error)] ++
        [
          message_failures_in_row,
          Atom.to_string(node()),
          pending.last_polled_at,
          Keyword.get(opts, :consume?)
        ]
    )

    announce(tenant_id, schedule_id)
  rescue
    error ->
      Logger.error(
        "[Schedules.State] Could not write schedule #{schedule_id}'s state: #{inspect(error)}"
      )

      :error
  end

  @doc """
  Clears what `schedule_id`'s runs counted, as a change of its mode to or
  from consume does: the run and message counters, the last runs, the last
  poll, receive and source error. A cron schedule's runs and a consumer's
  messages are not the same thing, so the counts of one are not carried
  into the other; a runner of the old mode that flushes later has its
  counts dropped (`flush/6`'s `consume?:`). The lease and the counts in a
  row stay: the runners own those. Announced like a write; `:ok`, or
  `:error` (logged).
  """
  @spec reset(String.t(), String.t()) :: :ok | :error
  def reset(schedule_id, tenant_id) do
    # Column names from this module's own atoms, fixed at compile time:
    # nothing a caller passes reaches the SQL text.
    counters =
      [:started, :done, :empty, :failed, :skipped | @consumer_counters]
      |> Enum.map_join(", ", &"#{&1} = 0")

    Repo.query!(
      "UPDATE pipeline_schedule_states SET #{counters}, last_runs = '{}', " <>
        "last_received_at = NULL, last_polled_at = NULL, last_consumer_error = NULL, " <>
        "last_consumer_error_at = NULL, updated_at = now() WHERE schedule_id = $1",
      [Ecto.UUID.dump!(schedule_id)]
    )

    announce(tenant_id, schedule_id)
  rescue
    error ->
      Logger.error(
        "[Schedules.State] Could not reset schedule #{schedule_id}'s counters: #{inspect(error)}"
      )

      :error
  end

  @doc """
  Takes this node's counts out of `schedule_id`'s `in_row_by_node`, as a
  runner that stops leaves them: a node that no longer runs the schedule
  does not speak for it. Announced like a write; `:ok`, or `:error`
  (logged).
  """
  @spec leave(String.t(), String.t()) :: :ok | :error
  def leave(schedule_id, tenant_id) do
    Repo.query!(
      "UPDATE pipeline_schedule_states SET in_row_by_node = in_row_by_node - $2 " <>
        "WHERE schedule_id = $1",
      [Ecto.UUID.dump!(schedule_id), Atom.to_string(node())]
    )

    announce(tenant_id, schedule_id)
  rescue
    error ->
      Logger.error(
        "[Schedules.State] Could not take this node out of schedule #{schedule_id}'s " <>
          "state: #{inspect(error)}"
      )

      :error
  end

  @doc """
  The counts in a row of each node that runs the schedule, from `state`'s
  `in_row_by_node`, as `{failures_in_row, message_failures_in_row}`, for
  the nodes among `nodes` (the cluster as it stands: a node that went away
  without stopping its runner says nothing). Without any, the schedule's
  own counts, the last writer's.
  """
  @spec in_row_by_node(map(), [node()]) :: [{non_neg_integer(), non_neg_integer()}]
  def in_row_by_node(state, nodes) do
    names = MapSet.new(nodes, &Atom.to_string/1)

    by_node =
      for {name, [failures, messages]} <- Map.get(state, :in_row_by_node) || %{},
          MapSet.member?(names, name),
          is_integer(failures) and is_integer(messages),
          do: {failures, messages}

    case by_node do
      [] ->
        [{Map.get(state, :failures_in_row) || 0, Map.get(state, :message_failures_in_row) || 0}]

      counts ->
        counts
    end
  end

  # The write stands whether or not the pages hear of it: a failed
  # announcement is logged and the flush is still `:ok`.
  defp announce(tenant_id, schedule_id) do
    case Phoenix.PubSub.broadcast(
           AlterneraProxy.PubSub,
           topic(tenant_id),
           {:schedule_state_changed, tenant_id, schedule_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning(
          "[Schedules.State] Could not announce schedule #{schedule_id}'s state: #{inspect(error)}"
        )

        :ok
    end
  end

  defp consumer_error({message, at}), do: [message, at]
  defp consumer_error(nil), do: [nil, nil]

  @doc """
  The failed runs in a row and a consumer's retried messages in a row the
  state holds for `schedule_id`, where a new runner goes on counting from
  (a restart, a move to another node), so the notification still comes at
  `notify_after_failures` and one raised before is still resolved. `{0, 0}`
  when there is no state yet, or when it cannot be read (logged).
  """
  @spec in_row(String.t()) :: {non_neg_integer(), non_neg_integer()}
  def in_row(schedule_id) do
    case Repo.query(
           "SELECT failures_in_row, message_failures_in_row FROM pipeline_schedule_states " <>
             "WHERE schedule_id = $1",
           [Ecto.UUID.dump!(schedule_id)]
         ) do
      {:ok, %{rows: [[failures, messages]]}} when is_integer(failures) and is_integer(messages) ->
        {failures, messages}

      {:ok, _none} ->
        {0, 0}

      {:error, error} ->
        Logger.error(
          "[Schedules.State] Could not read schedule #{schedule_id}'s failures: #{inspect(error)}"
        )

        {0, 0}
    end
  end
end
