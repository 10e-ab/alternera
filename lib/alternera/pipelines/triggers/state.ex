defmodule Alternera.Pipelines.Triggers.State do
  @moduledoc """
  Writes a trigger's counters and last runs to its
  `Pipelines.TriggerState` row, one per environment it runs in: every
  function takes the unit (`Triggers.Unit`).

  A runner gathers its runs' results and skips in memory and writes them
  with `flush/5` at most every `flush_every_ms/0`. The write adds to the
  counters and puts the new runs in front of `last_runs`, keeping
  `history_size/0`, in one statement, so that two nodes running a spread
  trigger never lose each other's counts.

  `failures_in_row` and `message_failures_in_row` are the runner's own
  counts, written as they stand: under `spread` they are the last writer's,
  which a new runner goes on from (`in_row/1`). Each node's are also kept
  under its name in `in_row_by_node`, until its runner stops (`leave/2`),
  so the Triggers tab shows the worst node's (`in_row_by_node/2`).

  Every write is announced on `topic/1` as
  `{:trigger_state_changed, tenant_id, trigger_id}`, so the pages that
  show the state read it again (the Triggers tab). A runner writes at most
  every `flush_every_ms/0` and only when something happened, so the
  announcements are as rare as the writes.

  A source trigger's counters add the same way; its `last_received_at`,
  `last_polled_at` and its last consumer error take the newer of the two
  writes, so a slow node's flush never puts an older one back.
  """

  require Logger

  alias Alternera.Pipelines.Triggers.Unit
  alias Alternera.Repo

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
  def topic(tenant_id), do: "pipeline_trigger_states:" <> tenant_id

  @doc """
  How often a runner writes what its runs did: #{@flush_every_ms} ms, or
  the app env `:trigger_state_flush_every_ms` (read through
  `Alternera.ScopedEnv`), which only a test sets so that it need not wait
  out a write.
  """
  @spec flush_every_ms() :: pos_integer()
  def flush_every_ms,
    do: Alternera.ScopedEnv.get(:trigger_state_flush_every_ms, @flush_every_ms)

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
  Writes `pending` for `unit` of `tenant_id`, with `failures_in_row`
  and a consumer's `message_failures_in_row` (its retried messages in a
  row), both as the trigger's and as this node's (`in_row_by_node`), and
  announces the write on `topic/1`. `:ok`, or `:error` (logged), in which
  case the caller keeps `pending`. A trigger deleted meanwhile is `:ok`:
  its counts are dropped, since no later write could keep them.
  """
  @spec flush(
          Unit.t(),
          String.t(),
          pending(),
          non_neg_integer(),
          non_neg_integer()
        ) :: :ok | :error
  def flush(unit, tenant_id, pending, failures_in_row, message_failures_in_row) do
    # Nothing is written for an environment deleted meanwhile
    # (`Unit.place_held?/1`); the runner there stops at the next reconcile.
    {:ok, _written?} =
      Repo.transaction(fn ->
        Unit.place_held?(unit) and
          write(unit, tenant_id, pending, failures_in_row, message_failures_in_row)
      end)

    announce(tenant_id, unit)
  rescue
    # The trigger, or its tenant, was deleted while a runner still held
    # counts for it: its runner is being stopped, and there is no row to
    # write them to now or later, so they are dropped rather than kept for
    # a write that can only fail again.
    error in Postgrex.Error ->
      if foreign_key_violation?(error) do
        Logger.warning(
          "[Triggers.State] Trigger #{Unit.label(unit)} is gone: its last counts were not written"
        )

        :ok
      else
        write_failed(unit, error)
      end

    error ->
      write_failed(unit, error)
  end

  defp foreign_key_violation?(%Postgrex.Error{postgres: %{code: :foreign_key_violation}}),
    do: true

  defp foreign_key_violation?(_error), do: false

  defp write_failed(unit, error) do
    Logger.error(
      "[Triggers.State] Could not write trigger #{Unit.label(unit)}'s state: #{inspect(error)}"
    )

    :error
  end

  defp write(unit, tenant_id, pending, failures_in_row, message_failures_in_row) do
    Repo.query!(
      """
      INSERT INTO pipeline_trigger_states
        (trigger_id, environment_id, tenant_id, started, done, empty, failed, skipped, failures_in_row,
         last_runs, received, acked, retried, rejected, settle_failed, polls, empty_polls,
         last_received_at, last_consumer_error, last_consumer_error_at,
         message_failures_in_row, in_row_by_node, last_polled_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb[], $11, $12, $13, $14, $15, $16, $17,
              $18, $19, $20, $21, jsonb_build_object($22::text, jsonb_build_array($9::bigint, $21::bigint)),
              $23, now())
      ON CONFLICT (trigger_id, environment_id) DO UPDATE SET
        started = pipeline_trigger_states.started + EXCLUDED.started,
        done = pipeline_trigger_states.done + EXCLUDED.done,
        empty = pipeline_trigger_states.empty + EXCLUDED.empty,
        failed = pipeline_trigger_states.failed + EXCLUDED.failed,
        skipped = pipeline_trigger_states.skipped + EXCLUDED.skipped,
        failures_in_row = EXCLUDED.failures_in_row,
        message_failures_in_row = EXCLUDED.message_failures_in_row,
        in_row_by_node = pipeline_trigger_states.in_row_by_node || EXCLUDED.in_row_by_node,
        last_runs = (EXCLUDED.last_runs || pipeline_trigger_states.last_runs)[1:#{@history}],
        received = pipeline_trigger_states.received + EXCLUDED.received,
        acked = pipeline_trigger_states.acked + EXCLUDED.acked,
        retried = pipeline_trigger_states.retried + EXCLUDED.retried,
        rejected = pipeline_trigger_states.rejected + EXCLUDED.rejected,
        settle_failed = pipeline_trigger_states.settle_failed + EXCLUDED.settle_failed,
        polls = pipeline_trigger_states.polls + EXCLUDED.polls,
        empty_polls = pipeline_trigger_states.empty_polls + EXCLUDED.empty_polls,
        last_received_at =
          GREATEST(pipeline_trigger_states.last_received_at, EXCLUDED.last_received_at),
        last_polled_at =
          GREATEST(pipeline_trigger_states.last_polled_at, EXCLUDED.last_polled_at),
        last_consumer_error =
          CASE WHEN EXCLUDED.last_consumer_error_at IS NOT NULL AND
                    (pipeline_trigger_states.last_consumer_error_at IS NULL OR
                     EXCLUDED.last_consumer_error_at > pipeline_trigger_states.last_consumer_error_at)
               THEN EXCLUDED.last_consumer_error
               ELSE pipeline_trigger_states.last_consumer_error END,
        last_consumer_error_at =
          GREATEST(pipeline_trigger_states.last_consumer_error_at,
                   EXCLUDED.last_consumer_error_at),
        updated_at = now()
      """,
      Unit.params(unit) ++
        [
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
          pending.last_polled_at
        ]
    )

    true
  end

  @doc """
  Takes this node's counts out of `unit`'s `in_row_by_node`, as a
  runner that stops leaves them: a node that no longer runs the trigger
  does not speak for it. Announced like a write; `:ok`, or `:error`
  (logged).
  """
  @spec leave(Unit.t(), String.t()) :: :ok | :error
  def leave(unit, tenant_id) do
    Repo.query!(
      "UPDATE pipeline_trigger_states SET in_row_by_node = in_row_by_node - $3 " <>
        "WHERE trigger_id = $1 AND environment_id = $2",
      Unit.params(unit) ++ [Atom.to_string(node())]
    )

    announce(tenant_id, unit)
  rescue
    error ->
      Logger.error(
        "[Triggers.State] Could not take this node out of trigger #{Unit.label(unit)}'s " <>
          "state: #{inspect(error)}"
      )

      :error
  end

  @doc """
  The counts in a row of each node that runs the trigger, from `state`'s
  `in_row_by_node`, as `{failures_in_row, message_failures_in_row}`, for
  the nodes among `nodes` (the cluster as it stands: a node that went away
  without stopping its runner says nothing). Without any, the trigger's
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
  defp announce(tenant_id, {trigger_id, _environment_id} = unit) do
    case Phoenix.PubSub.broadcast(
           Alternera.PubSub,
           topic(tenant_id),
           {:trigger_state_changed, tenant_id, trigger_id}
         ) do
      :ok ->
        :ok

      {:error, error} ->
        Logger.warning(
          "[Triggers.State] Could not announce trigger #{Unit.label(unit)}'s state: " <>
            inspect(error)
        )

        :ok
    end
  end

  defp consumer_error({message, at}), do: [message, at]
  defp consumer_error(nil), do: [nil, nil]

  @doc """
  The failed runs in a row and a consumer's retried messages in a row the
  state holds for `unit`, where a new runner goes on counting from
  (a restart, a move to another node), so the notification still comes at
  `notify_after_failures` and one raised before is still resolved. `{0, 0}`
  when there is no state yet, or when it cannot be read (logged).
  """
  @spec in_row(Unit.t()) :: {non_neg_integer(), non_neg_integer()}
  def in_row(unit) do
    case Repo.query(
           "SELECT failures_in_row, message_failures_in_row FROM pipeline_trigger_states " <>
             "WHERE trigger_id = $1 AND environment_id = $2",
           Unit.params(unit)
         ) do
      {:ok, %{rows: [[failures, messages]]}} when is_integer(failures) and is_integer(messages) ->
        {failures, messages}

      {:ok, _none} ->
        {0, 0}

      {:error, error} ->
        Logger.error(
          "[Triggers.State] Could not read trigger #{Unit.label(unit)}'s failures: " <>
            inspect(error)
        )

        {0, 0}
    end
  end
end
