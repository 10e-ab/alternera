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

  ## Declared offline

  An administrator can declare the database offline before they stop it
  (`DatabaseHealth.Declaration`). The state is then `:offline`, whatever the
  check finds, and the probe's question is all that is asked of the database:
  no heartbeat and no batch, and every query is refused (`Repo.refuse/1`), since
  what is saved now may be lost to whoever moves the database. What it answers
  is in `status/0`, so that whoever ends it can see that the database is back.
  On a node that starts meanwhile it takes effect once the copy of the sign-ins
  has been read (`SignInCopy.loaded?/0`).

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
  alias Alternera.Proxy.DatabaseHealth.Declaration
  alias Alternera.Proxy.DatabaseHealth.Verdict
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.RecordingSpool.Replayer
  alias Alternera.Proxy.SignInCopy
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
          reason: String.t() | nil,
          declared: %{by: String.t(), at: DateTime.t(), answers: answers()} | nil
        }

  @typedoc """
  What a database declared offline answers: it has answered all the time, it
  does not, or it does again since then.
  """
  @type answers :: :all_along | :no | {:since, DateTime.t()}

  @local_topic "database_health:local:"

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

  @doc "Whether the database answers and takes no changes."
  @spec cannot_save?() :: boolean()
  def cannot_save?, do: not up?() and status().state == :cannot_save

  @doc "The state, since when, and why. `active: false` with the mode off."
  @spec status() :: status()
  def status do
    if active?(),
      do: :persistent_term.get(@status_key, online()),
      else: %{online() | active: false}
  end

  defp online, do: %{active: true, state: :online, since: nil, reason: nil, declared: nil}

  @doc """
  Subscribes the caller to `{:database_health, status}`, sent when this node's
  `status/0` changes, and when `readable?/0` is true again.
  """
  @spec subscribe_local() :: :ok | {:error, term()}
  def subscribe_local, do: Phoenix.PubSub.subscribe(Alternera.PubSub, local_topic())

  defp local_topic, do: @local_topic <> Atom.to_string(node())

  @doc "Takes up what `Declaration` holds now. Answers when it is in effect."
  @spec follow_declaration() :: :ok
  def follow_declaration do
    if Process.whereis(__MODULE__), do: GenServer.call(__MODULE__, :follow_declaration), else: :ok
  end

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

  @doc """
  Has the database count as `:offline`, for `reason`, before this process runs:
  the node starts without it (`Alternera.Proxy.NodeSnapshot`).
  """
  @spec begin_offline(String.t()) :: :ok
  def begin_offline(reason) do
    create_words()
    RecordingOutage.database_down(%RuntimeError{message: reason})
    Repo.wait_for_connection(false)

    :persistent_term.put(
      @status_key,
      %{online() | state: :offline, since: DateTime.utc_now(:second), reason: reason}
    )

    publish_readable(false)
    :atomics.put(:persistent_term.get(@key), @active, 1)
  end

  defp create_words do
    if :persistent_term.get(@key, nil) == nil,
      do: :persistent_term.put(@key, :atomics.new(3, signed: true))
  end

  # -- server ------------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    :ok = DatabaseOfflineMode.subscribe_local()

    create_words()

    # Begun offline, by a node that started without the database or by this
    # process before it crashed, it stays so until it has asked.
    unless RecordingOutage.down?() and DatabaseOfflineMode.enabled?() do
      :atomics.put(:persistent_term.get(@key), @active, 0)
      publish_readable(true)
      Repo.wait_for_connection(true)
    end

    state = %{
      verdict: nil,
      declared: nil,
      answers: :all_along,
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
  def handle_call(:follow_declaration, _from, state) do
    {:reply, :ok, publish(state, follow(state))}
  end

  @impl true
  def handle_info({:database_offline_mode, _settings}, state), do: {:noreply, follow_mode(state)}

  def handle_info(:check, %{verdict: nil} = state), do: {:noreply, state}

  def handle_info(:check, %{task: nil} = state) do
    verdict = state.verdict
    ask = %{probe: state.connection, pool: state.pool, only_ask?: state.declared != nil}
    task = Task.async(fn -> check(ask, verdict) end)
    {:noreply, %{state | task: task, timer: nil}}
  end

  # One is running; the next is set when it ends.
  def handle_info(:check, state), do: {:noreply, %{state | timer: nil}}

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    verdict = Verdict.checked(state.verdict, result)
    checked = %{state | task: nil, answers: answers(state, result.probe), verdict: verdict}
    checked = if state.declared, do: checked, else: follow(checked)
    {:noreply, state |> publish(checked) |> schedule()}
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
        verdict = begin_verdict()

        begun = follow(%{state | verdict: verdict})

        :persistent_term.put(@status_key, online())
        :atomics.put(words, @active, 1)
        begun = publish(state, begun)
        Logger.info("[DatabaseHealth] checking the database every #{state.interval} ms")
        schedule(%{begun | connection: open(begun)}, 0)

      {false, %{}} ->
        :atomics.put(:persistent_term.get(@key), @active, 0)
        Logger.info("[DatabaseHealth] stopped: the offline mode is off")
        stop_probe(state)

      _as_it_is ->
        state
    end
  end

  defp begin_verdict do
    case if(active?(), do: :persistent_term.get(@status_key, nil)) do
      %{state: :offline, declared: nil, reason: reason} when is_binary(reason) ->
        Verdict.new(RecordingOutage.down?(), reason)

      _none ->
        Verdict.new(RecordingOutage.down?())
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
    Repo.refuse(nil)
    tell(status())
    %{state | verdict: nil, connection: nil, task: nil, timer: nil}
  end

  defp schedule(state, delay \\ nil)
  defp schedule(%{verdict: nil} = state, _delay), do: state

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :check, delay || state.interval)}
  end

  # -- the verdict -------------------------------------------------------------

  defp judge(state, judge), do: publish(state, %{state | verdict: judge.(state.verdict)})

  # Puts in force what `state` says where it differs from `before`.
  defp publish(_before, %{verdict: nil} = state), do: state

  defp publish(before, state) do
    was = effective(before)
    now = effective(state)
    described = described(state)
    told = :persistent_term.get(@status_key, nil)
    if described != told, do: :persistent_term.put(@status_key, described)
    back? = publish_queries(state, now)
    if now != was, do: changed(was, now, described.reason)
    # A check that was missed is not told of, but whoever did without a read
    # meanwhile is told that it can be made.
    if described != told or back?, do: tell(described)
    state
  end

  # A node that starts during the declared outage has no copy to sign anybody in
  # from, not even who is to end it. The declaration waits until it has been
  # read, which it is if the database answers.
  defp follow(state) do
    declared = if SignInCopy.loaded?(), do: Declaration.current()
    answers = if declared, do: answers_now(state.verdict), else: :all_along
    %{state | declared: declared, answers: answers}
  end

  defp effective(%{verdict: nil}), do: :online
  defp effective(%{declared: %{}}), do: :offline
  defp effective(%{verdict: verdict}), do: verdict.state

  defp answers_now(%{answered?: true}), do: :all_along
  defp answers_now(_verdict), do: :no

  defp answers(%{declared: nil}, _probe), do: :all_along
  defp answers(_state, {:error, _reason}), do: :no
  defp answers(%{answers: :no}, _answered), do: {:since, DateTime.utc_now()}
  defp answers(%{answers: answers}, _answered), do: answers

  defp tell(status) do
    Phoenix.PubSub.local_broadcast(Alternera.PubSub, local_topic(), {:database_health, status})
  end

  # Before the change is told of: what follows it writes to the database. True
  # when the database can be read again.
  defp publish_queries(state, now) do
    could? = readable?()
    can? = state.declared == nil and Verdict.readable?(state.verdict)
    Repo.refuse(if state.declared, do: "the database is declared offline")

    if Repo.waits_for_connection?() != (now != :offline),
      do: Repo.wait_for_connection(now != :offline)

    publish_readable(can?)
    can? and not could?
  end

  defp publish_readable(readable?),
    do: :atomics.put(:persistent_term.get(@key), @unanswered, if(readable?, do: 0, else: 1))

  defp changed(was, now, reason) do
    :telemetry.execute([:alternera, :database_health, :changed], %{}, %{
      from: was,
      to: now
    })

    case now do
      :online ->
        Logger.info("[DatabaseHealth] the database is back and can save")
        RecordingOutage.database_up()

      state ->
        Logger.error("[DatabaseHealth] the database is #{said(state)}: #{reason}")
        RecordingOutage.database_down(%RuntimeError{message: reason || said(state)})
    end
  end

  defp said(:offline), do: "offline"
  defp said(:cannot_save), do: "reachable but cannot save"

  defp described(%{declared: %{by: by, at: at}, answers: answers}) do
    %{
      active: true,
      state: :offline,
      since: at,
      reason: "declared offline by #{by}",
      declared: %{by: by, at: at, answers: answers}
    }
  end

  defp described(%{verdict: verdict}),
    do: %{online() | state: verdict.state, since: verdict.since, reason: verdict.reason}

  # -- asking ------------------------------------------------------------------

  # In a task: what was asked and answered, for `Verdict.checked/2`.
  defp check(ask, verdict) do
    last_ok = :atomics.get(:persistent_term.get(@key), @last_ok)

    {probe, connection} = probe_either(ask, verdict, last_ok)

    write =
      if probe == :writable and not ask.only_ask? and
           (verdict.state != :online or now_ms() - last_ok >= @quiet_ms),
         do: heartbeat(connection),
         else: :not_asked

    if write == :ok and verdict.state == :online,
      do: :atomics.put(:persistent_term.get(@key), @last_ok, now_ms())

    result = %{probe: probe, write: write, last_ok: last_ok, at: now_ms()}

    trial =
      if not ask.only_ask? and Verdict.trial_due?(verdict, result),
        do: Replayer.trial(verdict.trial_rows),
        else: :not_asked

    Map.put(result, :trial, trial)
  end

  # A server that has no connection left for the probe still answers the ones
  # the pool holds; the heartbeat then goes there too.
  defp probe_either(ask, verdict, last_ok) do
    case probe(ask.probe) do
      {:error, _reason} = error ->
        if Verdict.ask_pool?(verdict, last_ok, now_ms()),
          do: {pool_or(probe(ask.pool), error), ask.pool},
          else: {error, ask.probe}

      answer ->
        {answer, ask.probe}
    end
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
