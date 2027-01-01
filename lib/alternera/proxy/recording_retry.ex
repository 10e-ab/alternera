defmodule Alternera.Proxy.RecordingRetry do
  @moduledoc """
  Shared insert-failure classification, retry policy and salvage for the
  recording buffers (`ExchangeBuffer`, `WebSocketMessageBuffer`,
  `WebSocketSessionBuffer`, `TestExecutionBuffer`) and for the direct writers
  that run when a buffer is not in the path (`insert_with_retry/3`).

  Recording rows are never silently deleted (docs/design/WS_RECORDER_DROP_RETHINK.md):

    * `:retriable` — transient failures (connection loss, deadlock, resource
      exhaustion): rows stay in the buffer table and are retried on the next
      flush/retry tick.
    * `:poison` — the server rejected the DATA (constraint/encoding errors), so
      retrying identical bytes can never succeed. Poison rows are quarantined
      loudly (error log with row id + a per-buffer telemetry event) after a
      row-by-row salvage pass, so one bad row never takes its batchmates down
      with it. Quarantine is the only removal path and it is never silent.
    * **Retry is bounded — but ONLY for errors this module does not
      recognise.** `known_transient?/1` names every failure that means "the
      database did not accept this batch for a reason that has nothing to do
      with its bytes": the pool is down, the checkout exited, the server said
      SQLSTATE 08/40/53/57/58/XX. Those retry forever, because the rows are
      fine and the outage will end. Everything else that lands on the
      `:retriable` catch-all is an exception the classifier does not know, and
      THAT is what `max_age_ms/0` bounds: after the window such a row is
      quarantined loudly rather than pinning its batch forever
      (CONFORMANCE_FINDINGS.md F8: a `\\x85` header name did exactly that, once
      a second, until restart).

  The split matters in both directions. Without the bound, one misclassified
  poison row blocks a buffer until restart. Without the `known_transient?`
  exemption, a database that is merely down for longer than the window
  destroys every row buffered before it — an outage would be converted into
  permanent data loss, which is precisely what the never-drop policy forbids.
  It also keeps the salvage pass off the hot path of an outage: row-by-row
  inserts against a dead pool cost one checkout timeout EACH, serially, in the
  buffer process, so a known-transient failure must never trigger one.

  All inserts go through `insert_classified/2`, which adds
  `on_conflict: :nothing`: recording rows carry client-generated UUID primary
  keys, so retrying an already-landed row is a no-op instead of a
  unique_violation — replay after a crash or partial flush is idempotent.

  ## Using it from a buffer

  A buffer owns its ETS table, its broadcasts and its telemetry names; the
  policy above lives here. On a failed bulk insert it hands the batch over as
  `[{id, db_record, buffered_at_ms}]` and gets back the number of rows that
  became durable:

      RecordingRetry.handle_failed_batch(class, exception, rows, %{
        table: "http_exchanges",
        log_prefix: "[ExchangeBuffer]",
        durable: &land_row/1,
        discard: &drop_row/1,
        telemetry: &emit_error_telemetry/1
      })
  """

  require Logger

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.RecordingCopy
  alias Alternera.Proxy.RecordingRetry.PoolExitError
  alias Alternera.Proxy.Representable
  alias Alternera.TrafficRepo

  @type classification :: :retriable | :poison

  @typedoc """
  What a buffer must supply to `handle_failed_batch/4` and
  `salvage_row_by_row/3`.

    * `:table` / `:log_prefix` — the pg table to insert into and the buffer's
      log tag.
    * `:durable` — runs for every row that is now in the database (inserted,
      or already present via `on_conflict: :nothing`). The buffer deletes the
      row from its table here and does its post-insert work (broadcasts…).
    * `:discard` — runs for every row that will NEVER be recorded (poison, or
      retry budget spent). The buffer deletes the row from its table; the log
      line and the telemetry event are emitted here, so a buffer cannot forget
      them.
    * `:telemetry` — optional; called with the error event names
      (`:bulk_insert_retrying`, `:bulk_insert_retry_exhausted`,
      `:bulk_insert_rejected`, `:poison_row_quarantined`,
      `:retry_exhausted_quarantined`). Defaults to a no-op.
    * `:row_subject` — optional; names a row for `salvage_direct/2`'s
      lost-row log. Defaults to the row id.
    * `:insert` / `:now_ms` — test seams. `:insert` doubles as the repo
      indirection for a writer that runs off an unlinked `Task`.

  `:discard` is required of a buffer and meaningless to a direct writer, which
  has no buffer table to delete from; it defaults to a no-op.
  """
  @type ctx :: %{
          required(:table) => String.t(),
          required(:log_prefix) => String.t(),
          required(:durable) => (term() -> any()),
          optional(:discard) => (term() -> any()),
          optional(:telemetry) => (atom() -> any()),
          optional(:row_subject) => (term() -> String.t()),
          optional(:insert) => (String.t(), [map()] -> term()),
          optional(:now_ms) => integer()
        }

  @typedoc """
  A buffered row: its id, the row to insert, and when it was buffered.

  Buffers stamp rows either with `System.monotonic_time(:millisecond)` (the
  three proxy buffers) or with a `DateTime` (`TestExecutionBuffer`, which also
  feeds it to `StreamBuffer.fresh?/1`). Both are ages; `overdue_ids/3` reads
  either rather than making the buffers keep two clocks per row.
  """
  @type row :: {term(), map(), integer() | DateTime.t()}

  @default_max_age_ms 10 * 60 * 1_000

  @doc """
  How long a row may keep failing with an UNRECOGNISED error before its next
  failure quarantines it. `config :alternera, :recording_retry,
  max_age_ms: …` — one policy for every recording buffer.

  Failures that `known_transient?/1` recognises never consume this budget.
  """
  @spec max_age_ms() :: pos_integer()
  def max_age_ms do
    :alternera
    |> Application.get_env(:recording_retry, [])
    |> Keyword.get(:max_age_ms, @default_max_age_ms)
  end

  @doc """
  True when `exception` means the database never got a chance to judge the
  row — the pool is unavailable, the checkout exited, or the server reported
  a connectivity/resource/internal condition (SQLSTATE 08, 40, 53, 57, 58,
  XX), or that it only reads (25006).

  These rows are retried indefinitely: the bytes are not the problem, so
  quarantining them would delete good recordings because of an outage. Every
  other `:retriable` exception is one the classifier does not recognise, and
  is bounded by `max_age_ms/0`.
  """
  @spec known_transient?(Exception.t()) :: boolean()
  def known_transient?(%DBConnection.ConnectionError{}), do: true
  def known_transient?(%PoolExitError{}), do: true

  # A read-only transaction: the server is a standby, or was made read-only. Every
  # row is refused alike, so it is the server's state and not the row.
  def known_transient?(%Postgrex.Error{postgres: %{pg_code: "25006"}}), do: true

  def known_transient?(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2)>> <> _}}),
    do: class in ~w(08 40 53 57 58 XX)

  def known_transient?(_), do: false

  @doc """
  The ids in `rows` (`[{id, _db_record, buffered_at_ms}]`) whose retry budget
  is spent at `now_ms`, given that the batch failed with `exception`.

  Always `[]` for a `known_transient?/1` failure: an outage must not age rows
  out of the buffer.
  """
  @spec overdue_ids([row()], Exception.t(), integer()) :: [term()]
  def overdue_ids(rows, exception, now_ms) do
    if known_transient?(exception) do
      []
    else
      max_age = max_age_ms()

      for {id, _db_record, buffered_at} <- rows,
          overdue?(buffered_at, max_age, now_ms),
          do: id
    end
  end

  # `now_ms` is the monotonic clock the proxy buffers stamp with; a row
  # stamped with a DateTime is aged against wall-clock instead. Reading the
  # wrong one raises (`:erlang.-/2` on a DateTime), which used to take the
  # buffer's GenServer down from inside its flush.
  defp overdue?(buffered_at, max_age_ms, now_ms) when is_integer(buffered_at),
    do: now_ms - buffered_at >= max_age_ms

  defp overdue?(%DateTime{} = buffered_at, max_age_ms, _now_ms),
    do: DateTime.diff(DateTime.utc_now(), buffered_at, :millisecond) >= max_age_ms

  @doc """
  Bulk insert with error classification. Returns `{:ok, count}` or
  `{:error, :retriable | :poison, exception}`. Never raises.

  Rows refused as poison are tried once more with the bytes a jsonb column
  cannot hold escaped (`Alternera.Proxy.Representable`), so `:poison` comes
  back only for a row that still cannot be stored.

  `:repo` overrides the repo to write through (default `TrafficRepo`). Writers
  reached from an unlinked `Task` use it for the `:traffic_repo` app-env
  indirection, which tests point at the sandboxed main `Repo` so the write is
  visible to the reads asserting on it.

  `:copy_min_rows` lets a batch of at least that many rows go with `COPY`
  (`Alternera.Proxy.RecordingCopy`), which is cheaper per row but costs more
  round trips. A batch `COPY` does not take goes with `insert_all`, whose
  verdict is the one that counts: a row that is already in the table is
  skipped there, and a rejected one is classified as ever. Only a lost
  connection is not tried again at once. Without the option every batch goes
  with `insert_all`.
  """
  @spec insert_classified(String.t(), [map()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, classification(), Exception.t()}
  def insert_classified(pg_table, db_records, opts \\ []) do
    repo = Keyword.get(opts, :repo, TrafficRepo)
    copy? = length(db_records) >= Keyword.get(opts, :copy_min_rows, :infinity)

    with {:error, :poison, e} = refused <- insert_once(repo, pg_table, db_records, copy?) do
      # Refused for good. Bytes that a jsonb column cannot hold (not UTF-8, or
      # NUL) are the one refusal that can be mended without changing what the
      # row says: `Representable` writes them as `\\xHH` and the rows are
      # tried once more. A request must not be able to keep itself out of the
      # record by carrying such a byte. The normal path pays nothing, and a
      # batch with nothing to mend is not tried again.
      case repair(db_records) do
        :unchanged ->
          refused

        {:repaired, repaired, count} ->
          Logger.warning(
            "[RecordingRetry] #{count} #{pg_table} row(s) hold bytes that cannot be stored " <>
              "(#{Exception.message(e)}); recording them with those bytes escaped as \\xHH"
          )

          insert_once(repo, pg_table, repaired, copy?)
      end
    end
  end

  defp insert_once(repo, pg_table, db_records, copy?) do
    attempt(fn ->
      (copy? && copy(repo, pg_table, db_records)) || insert_all(repo, pg_table, db_records)
    end)
  end

  @doc """
  Runs one database write of a recording buffer once, without the ladder of
  `run_with_retry/2`: `{:ok, result}`, or the error classified as
  `insert_classified/3` classifies one. Never raises, and keeps the outage
  flag (`RecordingOutage`) up to date either way, through `DatabaseHealth`.
  """
  @spec attempt((-> result)) ::
          {:ok, result} | {:error, classification(), Exception.t()}
        when result: term()
  def attempt(fun) when is_function(fun, 0) do
    result = fun.()
    DatabaseHealth.write_ok()
    {:ok, result}
  rescue
    e -> {:error, classify(e), e} |> note_outage()
  catch
    # A pool checkout that timed out or a pool that is not running. Keeps its
    # own type so `known_transient?/1` can exempt it from the retry budget.
    :exit, reason -> {:error, :retriable, %PoolExitError{reason: reason}} |> note_outage()
  end

  defp insert_all(repo, pg_table, db_records) do
    {count, _} = repo.insert_all(pg_table, db_records, on_conflict: :nothing)
    count
  end

  # The rows written, or nil when they are to go with `insert_all`.
  defp copy(repo, pg_table, db_records) do
    case RecordingCopy.insert(repo, pg_table, db_records) do
      {:ok, count} ->
        count

      :not_written ->
        nil

      # The database is away: `insert_all` would only wait for it as well.
      {:error, %DBConnection.ConnectionError{} = e} ->
        raise e

      {:error, e} ->
        Logger.warning(
          "[RecordingRetry] COPY of #{length(db_records)} #{pg_table} row(s) was refused " <>
            "(#{Exception.message(e)}); inserting them instead"
        )

        nil
    end
  end

  defp repair(db_records) do
    {repaired, count} =
      Enum.map_reduce(db_records, 0, fn db_record, count ->
        case Representable.record(db_record) do
          :unchanged -> {db_record, count}
          {:repaired, repaired, _fields} -> {repaired, count + 1}
        end
      end)

    if count == 0, do: :unchanged, else: {:repaired, repaired, count}
  end

  # A known-transient failure is the database being away (or too slow to
  # take a checkout): the outage flag follows it (`RecordingOutage`).
  defp note_outage({:error, :retriable, exception} = result) do
    if known_transient?(exception), do: DatabaseHealth.write_failed(exception)
    result
  end

  defp note_outage(result), do: result

  @default_direct_backoffs_ms [50, 150, 400, 1000]

  @doc """
  The ladder `insert_with_retry/3` sleeps through, in ms, one entry per retry.
  `config :alternera, :recording_retry, direct_backoffs_ms: […]`.

  Set it to `[]` to make direct writers attempt exactly once. Prefer zeroed
  entries over an empty ladder in the test suite: the retries then still run,
  so the production shape is exercised, at no wall-clock cost.
  """
  @spec direct_backoffs_ms() :: [non_neg_integer()]
  def direct_backoffs_ms do
    :alternera
    |> Application.get_env(:recording_retry, [])
    |> Keyword.get(:direct_backoffs_ms, @default_direct_backoffs_ms)
  end

  @doc """
  Insert `db_records` for a writer that has NO buffer table behind it,
  retrying transient failures inline on a bounded backoff ladder.

  A buffered writer parks a failed row and retries it on the next flush tick,
  so its budget can be unbounded for the failures `known_transient?/1`
  recognises. A direct writer holds the only copy of the row in the memory of
  the recording task it runs on, so it retries in place — and that ladder MUST
  be bounded, or an outage would pin one sleeping process per unrecorded row.
  Bounded retry is strictly weaker than a buffer, which is why a direct write
  is the fallback and not the design.

  Returns `{:ok, count}` once the rows are durable, or `{:error, class,
  exception}` when the ladder is spent (`:retriable`) or the bytes were
  rejected (`:poison`). BOTH error returns mean the rows will never be
  recorded, so every caller must log them — a lost recording row is never
  silent (docs/design/WS_RECORDER_DROP_RETHINK.md).

  `count` is "rows now durable", not "rows this statement wrote": under
  `on_conflict: :nothing` a skipped row is one whose id is ALREADY in the
  table, so it is counted too. Any `{:ok, _}` therefore means the rows are
  recorded, and callers neither need to special-case zero nor infer whether a
  retry happened from the options they passed in. A replay of an
  already-recorded id is a no-op, never data loss.

  `retry_budget_applies?/1` decides which `:retriable` exceptions are worth
  sleeping on.

  Options: `:backoffs` — ms to sleep before each retry, one entry per retry
  (default `direct_backoffs_ms/0`); `:repo` — as in `insert_classified/3`;
  `:insert` — test seam with the same contract as `insert_classified/3`.
  """
  @spec insert_with_retry(String.t(), [map()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, classification(), Exception.t()}
  def insert_with_retry(pg_table, db_records, opts \\ []) do
    repo = Keyword.get(opts, :repo, TrafficRepo)
    insert = Keyword.get(opts, :insert, &insert_classified(&1, &2, repo: repo))
    backoffs = Keyword.get_lazy(opts, :backoffs, &direct_backoffs_ms/0)

    do_insert_with_retry(pg_table, db_records, backoffs, insert)
  end

  defp do_insert_with_retry(pg_table, db_records, backoffs, insert) do
    case insert.(pg_table, db_records) do
      # Zero rows inserted under `on_conflict: :nothing` means every row was
      # skipped for a conflict, and `(tenant_id, id)` is the ONLY unique index
      # on the recording tables — so the conflict can only be this row's own
      # id. The rows are already in the table: durable, not lost.
      #
      # It does not matter whether the earlier insert was a retry inside this
      # call or a separate replay of the same caller-supplied id; both are
      # no-ops, and neither may be reported as data loss.
      {:ok, 0} ->
        {:ok, length(db_records)}

      {:ok, count} ->
        {:ok, count}

      {:error, :poison, error} ->
        # The server judged the bytes. Retrying identical bytes cannot change
        # that verdict, so the ladder is not entered at all.
        {:error, :poison, error}

      {:error, :retriable, error} ->
        case backoffs do
          [delay | rest] ->
            if retry_budget_applies?(error) do
              Process.sleep(delay)
              do_insert_with_retry(pg_table, db_records, rest, insert)
            else
              {:error, :retriable, error}
            end

          [] ->
            {:error, :retriable, error}
        end
    end
  end

  @doc """
  Run `fun` under the same ladder, classification and budget policy as
  `insert_with_retry/3`, for a direct writer whose work is NOT a single
  `insert_all` — an `UPDATE` of an existing row, or a write that goes through
  Ash rather than the repo.

  `fun` fails by raising, by exiting (a pool checkout that never came back),
  or by returning `{:error, reason}`; anything else it returns is success and
  comes back as `{:ok, result}`. Returning the error rather than logging it
  keeps the wording at the call site, where the operator-facing subject of the
  write is known — pair it with `log_lost_row/4`.

  `fun` MUST be idempotent or safe to repeat: a retry re-runs it whole.

  Same bound and the same reason as `insert_with_retry/3`: a direct writer
  holds the only copy of the row, so it retries in place, and that ladder must
  stay bounded or an outage pins one sleeping process per unrecorded row.
  """
  @spec run_with_retry((-> result), keyword()) ::
          {:ok, result} | {:error, classification(), Exception.t()}
        when result: term()
  def run_with_retry(fun, opts \\ []) when is_function(fun, 0) do
    do_run_with_retry(fun, Keyword.get_lazy(opts, :backoffs, &direct_backoffs_ms/0))
  end

  defp do_run_with_retry(fun, backoffs) do
    case fun.() do
      {:error, reason} -> retry_or_give_up(fun, backoffs, reason)
      result -> {:ok, result}
    end
  rescue
    error -> retry_or_give_up(fun, backoffs, error)
  catch
    # A checkout that exited rather than returned. `insert_classified/3`
    # already treats this as transient; a thunk-based writer that did not
    # catch it just died, taking its row with it and logging NOTHING.
    :exit, reason -> retry_or_give_up(fun, backoffs, %PoolExitError{reason: reason})
  end

  defp retry_or_give_up(fun, backoffs, error) do
    case {classify(error), backoffs} do
      {:retriable, [delay | rest]} ->
        if retry_budget_applies?(error) do
          Process.sleep(delay)
          do_run_with_retry(fun, rest)
        else
          {:error, :retriable, error}
        end

      {class, _} ->
        {:error, class, error}
    end
  end

  @doc """
  Whether a `:retriable` exception is worth spending retry BUDGET on, i.e.
  whether waiting can change the outcome.

  Companion to `classify/1`, and the place to add the next exception of this
  kind — the distinction belongs here, next to the taxonomy it refines, not
  inline in the retry loop.

  `DBConnection.OwnershipError` is a write from a process that owns no sandbox
  connection. It stays `:retriable` for `classify/1` because a BUFFERED row can
  still land after a later `Sandbox.allow/3` — the buffer keeps it and costs
  nothing to hold. What no delay ever fixes is the in-place, sleeping ladder:
  the same process is refused identically on every attempt, so the sleeps only
  cost the test suite time.
  """
  @spec retry_budget_applies?(Exception.t()) :: boolean()
  def retry_budget_applies?(%DBConnection.OwnershipError{}), do: false
  def retry_budget_applies?(_), do: true

  @doc """
  Log a recording row that will never reach the database.

  Both failure classes of `insert_with_retry/3` mean the same thing to an
  operator — this row is gone — so they are reported the same way, from one
  place, rather than re-worded at each writer. `what` names the write
  ("test execution insert", "insert of 3 pipeline executions for exchange …").

  Never silent: a lost recording row is always error level
  (docs/design/WS_RECORDER_DROP_RETHINK.md).
  """
  @spec log_lost_row(String.t(), String.t(), classification(), Exception.t()) :: :ok
  def log_lost_row(log_prefix, what, :retriable, error) do
    Logger.error(
      "#{log_prefix} #{what} could not be written after retries — " <>
        "not recorded: #{inspect(error)}"
    )
  end

  # Deliberately does NOT say "by the database": the dominant poison classes
  # (the JSON encoder's `{:invalid_byte, _}`, `DBConnection.EncodeError` — see
  # `classify/1`) are raised client-side and the server never sees the row, so
  # an operator sent looking for a rejected statement in the Postgres log would
  # find nothing.
  def log_lost_row(log_prefix, what, :poison, error) do
    Logger.error(
      "#{log_prefix} #{what} was permanently rejected — by the database, or by the " <>
        "client-side encoder before the row was sent — not recorded: #{inspect(error)}"
    )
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
  the JSON encoder's `ErlangError` `{:invalid_byte, byte}` from the jsonb
  extension (a header name that is not UTF-8 headed for a `jsonb` column;
  `Jason.EncodeError` while Jason was the encoder) and
  `DBConnection.EncodeError` from a type extension. They carry no SQLSTATE and the bytes are the same on
  every retry, so they are poison. Measured 2026-08-22
  (CONFORMANCE_FINDINGS.md F8): a `\\x85` in a header name made
  `ExchangeBuffer` retry the same batch once a second, forever.

  Ash writers (`run_with_retry/2` with a resource action) never surface those
  shapes: Ash boxes the failure into an error class. `Ash.Error.Invalid` and
  `Ash.Error.Forbidden` are its verdicts on the data — poison, unless a
  wrapped error says the database never judged the row at all.

  Unknown exception types default to `:retriable`: keeping a row too long is
  recoverable, deleting it is not. They are the only `:retriable` failures
  the `max_age_ms/0` budget applies to — see `known_transient?/1`.
  """
  @spec classify(Exception.t()) :: classification()
  def classify(%DBConnection.ConnectionError{}), do: :retriable
  def classify(%PoolExitError{}), do: :retriable
  def classify(%DBConnection.EncodeError{}), do: :poison
  # The jsonb extension runs the JSON encoder client-side; a map key or value
  # that is not valid UTF-8 raises here, not at the server. Elixir's `JSON`
  # (`Alternera.PostgrexTypes`) raises the bare `:json` error; Jason's
  # is kept for a direct caller of Jason.
  #
  # Every reason the encoder gives is about the term, and the same term fails
  # the same way on every attempt: `:unexpected_end` for a value that stops
  # inside a UTF-8 sequence ("caf\xE9"), `{:unexpected_sequence, _}`,
  # `{:unsupported_type, _}`. Only `{:invalid_byte, _}` was listed here, and
  # one request with `?q=caf%E9` then kept its whole batch, every tenant's
  # rows in it, from landing for the retry window.
  def classify(%ErlangError{original: :unexpected_end}), do: :poison

  def classify(%ErlangError{original: {reason, _}})
      when reason in [:invalid_byte, :unexpected_sequence, :unsupported_type],
      do: :poison

  def classify(%Jason.EncodeError{}), do: :poison
  # A term the encoder has no implementation for (a tuple, a pid, a struct
  # without one) inside a jsonb field. It raises this, not the `:json` error
  # above, and as an unknown exception it kept its batch for the retry window.
  def classify(%Protocol.UndefinedError{}), do: :poison

  def classify(%Postgrex.Error{postgres: %{pg_code: "25006"}}), do: :retriable

  def classify(%Postgrex.Error{postgres: %{pg_code: <<class::binary-size(2)>> <> _}})
      when class in ~w(08 40 53 57 58 XX),
      do: :retriable

  def classify(%Postgrex.Error{postgres: %{}}), do: :poison

  # A writer that goes through Ash never raises the shapes above: Ash catches
  # the failure and hands back an error CLASS struct instead. `Invalid` and
  # `Forbidden` are its two verdicts on the data itself — a validation
  # failure, a constraint, a bad tenant, a policy denial — and the same attrs
  # earn the same verdict on every attempt, so they are poison. The wrapped
  # errors are still checked: an outage that Ash boxed up must keep meaning
  # "the database never judged this row".
  def classify(%Ash.Error.Invalid{errors: errors}), do: classify_ash(errors)
  def classify(%Ash.Error.Forbidden{errors: errors}), do: classify_ash(errors)

  def classify(_), do: :retriable

  defp classify_ash(errors) when is_list(errors) do
    if Enum.any?(errors, &ash_child_transient?/1), do: :retriable, else: :poison
  end

  defp classify_ash(_), do: :poison

  # `Ash.Error.Unknown.UnknownError` and friends carry the original exception
  # in `:error`; every other child is judged on its own struct.
  defp ash_child_transient?(%{error: %_{} = wrapped}), do: known_transient?(wrapped)
  defp ash_child_transient?(child), do: known_transient?(child)

  @doc """
  Apply a FAILED bulk insert to the batch it failed on. Returns the number of
  rows that became durable (0 unless a salvage pass ran).

  This is the whole retry policy in one place — every recording buffer calls
  it with the same `rows` shape and its own `ctx` callbacks, so the policy
  cannot drift between buffers:

    * `:poison` — the batch is salvaged row by row so the good rows land and
      only the genuinely poison ones are discarded.
    * `:retriable` with a `known_transient?/1` exception, or with no row past
      the retry window — the batch is kept, untouched, for the next tick. No
      per-row inserts: against a dead pool each one would cost a full checkout
      timeout in the buffer process.
    * `:retriable` with unrecognised exceptions and at least one row past the
      window — salvaged row by row; overdue rows that fail again are
      discarded, fresh ones stay.
  """
  @spec handle_failed_batch(classification(), Exception.t(), [row()], ctx()) ::
          non_neg_integer()
  def handle_failed_batch(:poison, exception, rows, ctx) do
    Logger.warning(
      "#{ctx.log_prefix} Bulk insert of #{length(rows)} records rejected " <>
        "(#{Exception.message(exception)}) — salvaging row-by-row"
    )

    telemetry(ctx, :bulk_insert_rejected)
    salvage_row_by_row(rows, ctx, MapSet.new())
  end

  def handle_failed_batch(:retriable, exception, rows, ctx) do
    now_ms = Map.get_lazy(ctx, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    case overdue_ids(rows, exception, now_ms) do
      [] ->
        Logger.warning(
          "#{ctx.log_prefix} Bulk insert of #{length(rows)} records hit a transient " <>
            "error, keeping for retry: #{Exception.message(exception)}"
        )

        telemetry(ctx, :bulk_insert_retrying)
        0

      overdue ->
        # The classifier does not recognise this error and some rows have been
        # carrying it past the retry window — the F8 shape. Salvage so the
        # batchmates land, and quarantine the overdue ones if they fail again.
        Logger.error(
          "#{ctx.log_prefix} Bulk insert of #{length(rows)} records failed again with an " <>
            "unrecognised error and #{length(overdue)} of them have been retrying for " <>
            "longer than #{max_age_ms()}ms — salvaging row-by-row; rows that still fail " <>
            "are QUARANTINED: #{Exception.message(exception)}"
        )

        telemetry(ctx, :bulk_insert_retry_exhausted)
        salvage_row_by_row(rows, ctx, MapSet.new(overdue))
    end
  end

  @doc """
  Insert `rows` one at a time so the good ones land and only the bad ones are
  discarded. Returns the number that became durable.

  `ctx.durable` runs for every row that is now durable; `ctx.discard` runs for
  every row that will never be recorded — a poison row, or a row in `overdue`
  that failed again. Rows that hit a transient error and are not overdue are
  left in the buffer for the next tick.

  `overdue` is a `MapSet` of ids for a BUFFERED writer, or `:all` for a DIRECT
  one (`salvage_direct/2`): a writer with no buffer table behind it has no
  next tick to keep a row for, so every failure there is a lost row. The
  policy — insert one at a time, land what lands, report what does not — is
  the same one either way, and lives only here.
  """
  @spec salvage_row_by_row([row()], ctx(), MapSet.t() | :all) :: non_neg_integer()
  def salvage_row_by_row(rows, ctx, overdue \\ MapSet.new()) do
    insert = Map.get(ctx, :insert, &insert_classified/2)

    Enum.reduce(rows, 0, fn {id, db_record, _buffered_at}, durable ->
      case insert.(ctx.table, [db_record]) do
        {:ok, _} ->
          ctx.durable.(id)
          durable + 1

        {:error, class, e} ->
          salvage_failure(class, id, e, ctx, overdue)
          durable
      end
    end)
  end

  @doc """
  `salvage_row_by_row/3` for a writer with NO buffer table behind it: a
  rejected batch is retried row by row, exactly once each, and every row that
  still fails is reported lost through `log_lost_row/4`.

  Exactly once, deliberately: a poison verdict never enters the ladder anyway,
  but a batch can hold a poison row AND meet a struggling pool, and paying a
  full ladder per row would burn N × the ladder serially in the writer's
  process — slowest exactly when the database is already in trouble.

  `ctx` is the buffer contract minus `:discard` (there is no buffer table to
  delete from), plus `:row_subject` — an optional `(id -> String.t())` naming
  the row for the lost-row log, so the operator-facing wording stays at the
  writer.
  """
  @spec salvage_direct([row()], ctx()) :: non_neg_integer()
  def salvage_direct(rows, ctx), do: salvage_row_by_row(rows, ctx, :all)

  # A direct writer holds the only copy of the row, so a failure of either
  # class is a lost row and is logged as one. A buffered writer keeps a
  # transient row for the next tick and only quarantines it once its retry
  # budget is spent.
  defp salvage_failure(class, id, e, ctx, :all) do
    log_lost_row(ctx.log_prefix, row_subject(ctx, id), class, e)
    telemetry(ctx, telemetry_event(class))
    discard(ctx, id)
  end

  defp salvage_failure(:retriable, id, e, ctx, overdue) do
    # An overdue row is only discarded for an error we still do not
    # recognise — a pool that went down mid-salvage must not consume the
    # budget it was exempt from a moment ago.
    if MapSet.member?(overdue, id) and not known_transient?(e) do
      Logger.error(
        "#{ctx.log_prefix} QUARANTINED row #{format_id(id)} — it kept failing with an " <>
          "unrecognised error for longer than the #{max_age_ms()}ms retry window " <>
          "and will NOT be recorded: #{Exception.message(e)}"
      )

      telemetry(ctx, :retry_exhausted_quarantined)
      discard(ctx, id)
    else
      Logger.warning(
        "#{ctx.log_prefix} row #{format_id(id)} hit a transient error during salvage, " <>
          "keeping for retry: #{Exception.message(e)}"
      )
    end
  end

  defp salvage_failure(:poison, id, e, ctx, _overdue) do
    Logger.error(
      "#{ctx.log_prefix} QUARANTINED poison row #{format_id(id)} — the database " <>
        "rejected it permanently and it will NOT be recorded: #{Exception.message(e)}"
    )

    telemetry(ctx, :poison_row_quarantined)
    discard(ctx, id)
  end

  defp telemetry_event(:poison), do: :poison_row_quarantined
  defp telemetry_event(:retriable), do: :retry_exhausted_quarantined

  defp row_subject(ctx, id) do
    case Map.get(ctx, :row_subject) do
      nil -> "row #{format_id(id)}"
      fun -> fun.(id)
    end
  end

  defp discard(ctx, id) do
    case Map.get(ctx, :discard) do
      nil -> :ok
      fun -> fun.(id)
    end
  end

  defp telemetry(ctx, event) do
    case Map.get(ctx, :telemetry) do
      nil -> :ok
      fun -> fun.(event)
    end
  end

  defp format_id(<<_::128>> = uuid), do: Ecto.UUID.cast!(uuid)
  defp format_id(id), do: inspect(id)
end
