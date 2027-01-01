defmodule Alternera.Proxy.DatabaseHealth do
  @moduledoc """
  Whether the database can be reached and can save, decided by asking it
  rather than by the first recording that fails. Runs while the
  installation's Database offline mode is on (`Alternera.DatabaseOfflineMode`).

  ## The three states

    * `:online`
    * `:cannot_save`: it answers, but writes fail. Its disk is full, or it is
      a standby that only reads;
    * `:offline`: it does not answer.

  A database that is only slow is `:online`. What a full recording buffer does
  then is the tenant's choice, and nothing else changes.

  ## The check

  Every two seconds the probe asks `pg_is_in_recovery()` with two seconds to
  answer, on a connection of its own, so that busy pools are never read as an
  absent database. Three failures in a row are `:offline`, unless a recording
  was saved meanwhile or the pool still answers (a server that has no
  connection left for the probe).

  Whether it can save is learnt from writes. The recordings' own are counted
  as they happen (`write_ok/0`, `write_failed/1`): three in a row that fail
  because of the server are `:cannot_save`. A refused row says nothing about
  the server, and a wait for a free connection that ran out says that it is
  slow. When nothing was saved for ten seconds, and all the while it is down,
  the probe writes this instance's row in `instance_registry` and waits for
  it to be on the server's disk.

  ## Coming back

  Three answers and three such writes in a row, and then a batch of
  recordings from the spool (`RecordingSpool.Replayer.trial/1`): a few bytes
  fit on a disk that has no room for a batch. If the batch fails the next one
  comes after ten seconds, then twenty, up to five minutes, each half the
  size. Only when it is saved is the database `:online`.

  ## Who follows it

  The state drives the flag the recording buffers read
  (`RecordingOutage`). While it is set the buffers write nothing
  (`up?/0`): each attempt would wait ten seconds or more for a connection.
  With the mode off this process asks nothing, and the flag follows the
  buffers' own inserts as it did before.

  Readers ask `readable?/0`, false from the first check that is not answered.
  And while the database is `:offline`, a query of `Alternera.Repo` does not
  wait for a connection (`Repo.wait_for_connection/1`): what a request looks up
  through a cache is answered from the cache's last copy at once.
  """

  use GenServer

  require Logger

  alias Alternera.DatabaseOfflineMode
  alias Alternera.InstanceIdentity
  alias Alternera.Proxy.DatabaseHealth.Verdict
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingSpool.Replayer
  alias Alternera.Repo

  @interval_ms 2_000
  @timeout_ms 2_000
  @quiet_ms 10_000
  @key {__MODULE__, :shared}

  # The words readers share with the process.
  @active 1
  @last_ok 2
  @unanswered 3
  @status_key {__MODULE__, :status}

  @type status :: %{
          active: boolean(),
          state: Verdict.state(),
          since: DateTime.t() | nil,
          reason: String.t() | nil
        }

  @doc "Whether recordings can be written now, as far as this node knows. One read of an atomic."
  @spec up?() :: boolean()
  def up?, do: not RecordingOutage.down?()

  @doc "Whether the buffers should leave the database alone: this process says it is down."
  @spec hold_writes?() :: boolean()
  def hold_writes?, do: RecordingOutage.down?() and active?()

  @doc "Whether the health check is running: the offline mode is on."
  @spec active?() :: boolean()
  def active? do
    case :persistent_term.get(@key, nil) do
      nil -> false
      words -> :atomics.get(words, @active) == 1
    end
  end

  @doc """
  Whether the database is worth asking: false from the first check it did not
  answer, before three of them make it `:offline`, until it answers again. A
  sign-in is then answered from the copy in memory (`SignInCopy`), which is
  current, so a single missed check costs nothing. Always true with the mode
  off. One read of an atomic.
  """
  @spec readable?() :: boolean()
  def readable? do
    case :persistent_term.get(@key, nil) do
      nil -> true
      words -> :atomics.get(words, @unanswered) == 0
    end
  end

  @doc "Whether the database is `:offline`: it does not answer."
  @spec offline?() :: boolean()
  def offline?, do: not readable?() and status().state == :offline

  @doc "The state, since when, and why. `active: false` with the mode off."
  @spec status() :: status()
  def status do
    if active?(),
      do: :persistent_term.get(@status_key, online()),
      else: %{online() | active: false}
  end

  defp online, do: %{active: true, state: :online, since: nil, reason: nil}

  @doc "A recording was saved."
  @spec write_ok() :: :ok
  def write_ok do
    if active?() do
      :atomics.put(:persistent_term.get(@key), @last_ok, now_ms())
    else
      RecordingOutage.database_up()
    end

    :ok
  end

  @doc """
  A write of recordings failed for a reason that has nothing to do with the
  rows (`RecordingRetry.known_transient?/1`).
  """
  @spec write_failed(Exception.t()) :: :ok
  def write_failed(exception) do
    cond do
      not active?() -> RecordingOutage.database_down(exception)
      Verdict.slow?(exception) -> :ok
      true -> GenServer.cast(__MODULE__, {:write_failed, exception})
    end

    :ok
  end

  # -- server ------------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = DatabaseOfflineMode.subscribe_local()

    if :persistent_term.get(@key, nil) == nil,
      do: :persistent_term.put(@key, :atomics.new(3, signed: true))

    :atomics.put(:persistent_term.get(@key), @active, 0)
    publish_readable(true)
    Repo.wait_for_connection(true)

    state = %{
      verdict: nil,
      connection: nil,
      task: nil,
      timer: nil,
      connect: opts[:connect] || (&connect/0),
      pool: opts[:pool] || (&ask_pool/2),
      interval: opts[:interval] || @interval_ms
    }

    {:ok, follow_mode(state)}
  end

  @impl true
  def handle_info({:database_offline_mode, _settings}, state), do: {:noreply, follow_mode(state)}

  def handle_info(:check, %{verdict: nil} = state), do: {:noreply, state}

  def handle_info(:check, %{task: nil} = state) do
    verdict = state.verdict
    ask = %{probe: state.connection, pool: state.pool}
    task = Task.async(fn -> check(ask, verdict) end)
    {:noreply, %{state | task: task, timer: nil}}
  end

  # One is running; the next is set when it ends.
  def handle_info(:check, state), do: {:noreply, %{state | timer: nil}}

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | task: nil} |> judge(&Verdict.checked(&1, result)) |> schedule()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %{ref: ref}} = state) do
    Logger.error("[DatabaseHealth] the check crashed: #{inspect(reason)}")
    {:noreply, schedule(%{state | task: nil})}
  end

  # The probe's connection has ended (a wrong password ends it too): a new one.
  def handle_info({:EXIT, pid, reason}, %{connection: pid} = state) do
    Logger.warning("[DatabaseHealth] the probe's connection ended: #{inspect(reason)}")
    {:noreply, %{state | connection: open(state)}}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info(message, state) do
    Logger.warning("[DatabaseHealth] unexpected message ignored: #{inspect(message, limit: 20)}")
    {:noreply, state}
  end

  @impl true
  def handle_cast({:write_failed, _exception}, %{verdict: nil} = state), do: {:noreply, state}

  def handle_cast({:write_failed, exception}, state) do
    last_ok = :atomics.get(:persistent_term.get(@key), @last_ok)
    message = Exception.message(exception)
    {:noreply, judge(state, &Verdict.write_failed(&1, message, last_ok))}
  end

  @impl true
  def terminate(_reason, state) do
    stop_probe(state)
    :ok
  end

  # -- on and off --------------------------------------------------------------

  defp follow_mode(state) do
    case {DatabaseOfflineMode.enabled?(), state.verdict} do
      {true, nil} ->
        words = :persistent_term.get(@key)
        :atomics.put(words, @last_ok, now_ms())
        # Begins as the buffers last saw it: the switch may be turned on in an
        # outage.
        verdict = Verdict.new(RecordingOutage.down?())
        :persistent_term.put(@status_key, described(verdict))
        publish_readable(Verdict.readable?(verdict))
        Repo.wait_for_connection(verdict.state != :offline)
        :atomics.put(words, @active, 1)
        Logger.info("[DatabaseHealth] checking the database every #{state.interval} ms")
        schedule(%{state | verdict: verdict, connection: open(state)}, 0)

      {false, %{}} ->
        :atomics.put(:persistent_term.get(@key), @active, 0)
        Logger.info("[DatabaseHealth] stopped: the offline mode is off")
        stop_probe(state)

      _as_it_is ->
        state
    end
  end

  # The buffers write again, and the flag is theirs: the first insert that
  # lands or fails sets it.
  defp stop_probe(%{connection: connection} = state) do
    if state.task, do: Task.shutdown(state.task, :brutal_kill)
    if state.timer, do: Process.cancel_timer(state.timer)

    if is_pid(connection) and Process.alive?(connection) do
      Process.unlink(connection)
      Process.exit(connection, :kill)
    end

    :atomics.put(:persistent_term.get(@key), @active, 0)
    publish_readable(true)
    Repo.wait_for_connection(true)
    %{state | verdict: nil, connection: nil, task: nil, timer: nil}
  end

  defp schedule(state, delay \\ nil)
  defp schedule(%{verdict: nil} = state, _delay), do: state

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :check, delay || state.interval)}
  end

  # -- the verdict -------------------------------------------------------------

  defp judge(%{verdict: nil} = state, _judge), do: state

  defp judge(state, judge) do
    before = state.verdict
    verdict = judge.(before)
    if verdict.state != before.state, do: changed(before, verdict)
    publish_readable(Verdict.readable?(verdict))
    %{state | verdict: verdict}
  end

  defp publish_readable(readable?),
    do: :atomics.put(:persistent_term.get(@key), @unanswered, if(readable?, do: 0, else: 1))

  defp changed(before, verdict) do
    :persistent_term.put(@status_key, described(verdict))
    Repo.wait_for_connection(verdict.state != :offline)

    :telemetry.execute([:alternera, :database_health, :changed], %{}, %{
      from: before.state,
      to: verdict.state
    })

    case verdict.state do
      :online ->
        Logger.info("[DatabaseHealth] the database is back and can save")
        RecordingOutage.database_up()

      state ->
        Logger.error("[DatabaseHealth] the database is #{said(state)}: #{verdict.reason}")
        RecordingOutage.database_down(%RuntimeError{message: verdict.reason || said(state)})
    end
  end

  defp said(:offline), do: "offline"
  defp said(:cannot_save), do: "reachable but cannot save"

  defp described(verdict),
    do: %{active: true, state: verdict.state, since: verdict.since, reason: verdict.reason}

  # -- asking ------------------------------------------------------------------

  # In a task: what was asked and answered, for `Verdict.checked/2`.
  defp check(ask, verdict) do
    last_ok = :atomics.get(:persistent_term.get(@key), @last_ok)

    # A server that has no connection left for the probe still answers the ones
    # the pool holds; the heartbeat then goes there too.
    {probe, connection} =
      case probe(ask.probe) do
        {:error, _reason} = error ->
          if Verdict.ask_pool?(verdict, last_ok, now_ms()),
            do: {pool_or(probe(ask.pool), error), ask.pool},
            else: {error, ask.probe}

        answer ->
          {answer, ask.probe}
      end

    write =
      if probe == :writable and (verdict.state != :online or now_ms() - last_ok >= @quiet_ms),
        do: heartbeat(connection),
        else: :not_asked

    if write == :ok and verdict.state == :online,
      do: :atomics.put(:persistent_term.get(@key), @last_ok, now_ms())

    result = %{probe: probe, write: write, last_ok: last_ok, at: now_ms()}

    trial =
      if Verdict.trial_due?(verdict, result),
        do: Replayer.trial(verdict.trial_rows),
        else: :not_asked

    Map.put(result, :trial, trial)
  end

  defp pool_or({:error, _reason}, error), do: error
  defp pool_or(answer, _error), do: answer

  defp probe(connection) do
    case query(connection, "SELECT pg_is_in_recovery()", []) do
      {:ok, %{rows: [[false]]}} -> :writable
      {:ok, %{rows: [[true]]}} -> :standby
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  # `synchronous_commit` is the server's default here, unlike on TrafficRepo:
  # the answer means that it is on disk.
  # The columns are without a time zone and hold UTC, whatever the session's is.
  @heartbeat """
  INSERT INTO instance_registry (id, instance_id, node_name, started_at, last_heartbeat_at,
                                 inserted_at, updated_at)
  SELECT gen_random_uuid(), $1, $2, utc, utc, utc, utc FROM (SELECT now() AT TIME ZONE 'utc' AS utc) AS clock
  ON CONFLICT (instance_id) DO UPDATE SET last_heartbeat_at = EXCLUDED.last_heartbeat_at, updated_at = EXCLUDED.updated_at
  """
  defp heartbeat(connection) do
    case query(connection, @heartbeat, [InstanceIdentity.id(), Atom.to_string(node())]) do
      {:ok, _result} -> :ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  # A query's timeout does not count its wait for a connection, which is up to
  # 15 s with the server away.
  defp ask_pool(sql, params) do
    task = Task.async(fn -> Repo.query(sql, params, timeout: @timeout_ms) end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      {:exit, reason} -> exit(reason)
      nil -> {:error, %RuntimeError{message: "no connection to the database server"}}
    end
  end

  defp query(nil, _sql, _params), do: {:error, %RuntimeError{message: "no connection"}}

  defp query(connection, sql, params) do
    answer =
      if is_function(connection),
        do: connection.(sql, params),
        else: Postgrex.query(connection, sql, params, timeout: @timeout_ms, queue: false)

    no_connection(answer)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, %RuntimeError{message: "no answer: #{inspect(reason, limit: 5)}"}}
  end

  # A connection that is down answers with advice on sizing a pool, which says
  # nothing about the database to whoever reads the reason on the Admin page.
  defp no_connection({:error, %DBConnection.ConnectionError{message: message} = error}) do
    if message =~ "connection not available",
      do: {:error, %RuntimeError{message: "no connection to the database server"}},
      else: {:error, error}
  end

  defp no_connection(answer), do: answer

  defp open(state) do
    case state.connect.() do
      {:ok, pid} ->
        pid

      {:error, reason} ->
        Logger.error("[DatabaseHealth] the probe has no connection: #{inspect(reason)}")
        nil
    end
  end

  # TrafficRepo's server and credentials, with one connection that is tried
  # again every second or two, and a checkout that gives up when the probe
  # does.
  defp connect do
    Alternera.Repo.config()
    |> Keyword.take([
      :hostname,
      :port,
      :username,
      :password,
      :database,
      :socket,
      :socket_dir,
      :socket_options,
      :ssl,
      :ssl_opts,
      :endpoints,
      :target_server_type
    ])
    |> Keyword.merge(
      pool_size: 1,
      name: nil,
      backoff_min: 500,
      backoff_max: 2_000,
      queue_target: 1_000,
      queue_interval: 1_000,
      timeout: @timeout_ms,
      connect_timeout: @timeout_ms,
      parameters: [application_name: "alternera_health"]
    )
    |> Keyword.delete(:name)
    |> Postgrex.start_link()
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
