defmodule Alternera.Plugins.CircuitBreaker.Server do
  @moduledoc """
  A Circuit breaker container's state on this node (`Plugins.CircuitBreaker.Gate`):
  whether calling the partner is worth trying.

  Settings, from the container or the step (`Gate.setting_errors/1` checks them):

    * `failures`: failures in a row that open the circuit;
    * `open_ms`: how long it stays open, every call refused
      (`circuit_open`) without reaching the partner;
    * `trial_calls`: the calls let through, once that time is up, to see
      whether the partner is back (half open). A trial that succeeds
      closes the circuit, one that fails opens it again;
    * `on`: the outcomes that are failures (`Gate.failure_kinds/0`,
      default `Gate.default_failures/0`). Any other answer from the
      partner is a success and starts the count again; a call the
      throttle refused never reached it and counts as neither.

  Opening, half-opening and closing are logged (a warning when it opens)
  and sent as telemetry, `[:alternera, :pipelines, :circuit_breaker,
  :state]` with the tenant, the name and both states. An open circuit is
  kept until its time is up, however idle; a closed one with nothing
  counted stops after a minute idle.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Plugins.CircuitBreaker.Gate

  @answer_ms 5_000
  @idle_ms 60_000
  @trials_out_retry_ms 1_000

  def start_link(key),
    do: GenServer.start_link(__MODULE__, key, name: Gate.via(key))

  @doc """
  Whether a call may go: `{:ok, pass}` to give to `report/2`, or
  `{:error, :open, retry_in_ms}` while the circuit is open, the time it
  stays open, and `{:error, :half_open, retry_in_ms}` while it is half
  open with every trial call out, a second (`@trials_out_retry_ms`), since
  when the trials end cannot be known. `retry_in_ms` is at least 1. The pass is
  `owner`'s: its exit gives a trial's place back. A held pass (`hold?`,
  a Circuit breaker step's) is kept even while closed, so a second
  report of it counts nothing.
  """
  @spec permit(Gate.guard(), keyword()) ::
          {:ok, tuple()} | {:error, :open | :half_open, pos_integer()}
  def permit(guard, opts \\ []) do
    owner = Keyword.get(opts, :owner, self())
    hold? = Keyword.get(opts, :hold?, false)
    wait = min(Keyword.get(opts, :answer_ms, @answer_ms), @answer_ms)
    call(guard, {:permit, guard.settings, owner, hold?, make_ref()}, now() + wait)
  end

  @doc "Reports what a permitted call came back with."
  @spec report(tuple(), Gate.outcome()) :: :ok
  def report({:circuit_breaker, nil, _ref}, _outcome), do: :ok

  def report({:circuit_breaker, pid, ref}, outcome),
    do: GenServer.cast(pid, {:report, ref, outcome})

  @doc "What the breaker holds now, for the screens that show it."
  def info(pid) do
    {:ok, GenServer.call(pid, :info)}
  catch
    :exit, _reason -> :gone
  end

  # `until`, in monotonic ms, ends the start of a breaker that is not running,
  # the wait for its answer and the second try together.
  defp call(guard, {:permit, _settings, _owner, _hold?, ref} = message, until, retried? \\ false) do
    key = {guard.tenant_id, Map.get(guard, :environment_id), guard.name}

    case Gate.whereis(key, left(until)) do
      {:ok, pid} ->
        try do
          GenServer.call(pid, message, left(until))
        catch
          :exit, {reason, _call} when reason in [:noproc, :normal] and not retried? ->
            call(guard, message, until, true)

          # It may still take the message later, for an owner that lives on (a
          # connection): the pass it then gives is given back at once, or a
          # trial would keep its place until the owner exits.
          :exit, reason ->
            report({:circuit_breaker, pid, ref}, :not_sent)
            let_through(guard, ref, reason)
        end

      {:error, reason} ->
        let_through(guard, ref, reason)
    end
  end

  # A breaker that cannot be asked lets the call through: it guards the
  # partner, and failing every call because of it would be worse.
  defp let_through(guard, ref, reason) do
    Logger.error(
      "[CircuitBreaker] #{guard.name} did not answer, letting the call through: #{inspect(reason)}"
    )

    {:ok, {:circuit_breaker, nil, ref}}
  end

  defp left(until), do: max(until - now(), 0)

  ## Server

  @impl true
  def init({tenant_id, environment_id, name}) do
    {:ok,
     %{
       tenant_id: tenant_id,
       environment_id: environment_id,
       name: name,
       settings: nil,
       state: :closed,
       failures: 0,
       open_until: nil,
       trials: %{},
       passes: %{}
     }, @idle_ms}
  end

  @impl true
  def handle_call({:permit, settings, pid, hold?, ref}, _from, state) do
    state = %{state | settings: settings} |> half_open_when_due(now())

    case state.state do
      # A held closed pass is kept, so that only its first report counts,
      # until its owner exits.
      :closed when hold? ->
        state = %{state | trials: Map.put(state.trials, ref, Process.monitor(pid))}
        reply({:reply, {:ok, {:circuit_breaker, self(), ref}}, put_pass(state, ref, :held)})

      # A closed pass is not kept: its report says it is one, and a caller
      # that never reports leaves nothing behind.
      :closed ->
        reply({:reply, {:ok, {:circuit_breaker, self(), {:closed, make_ref()}}}, state})

      :half_open ->
        if trial_count(state) < settings.trial_calls do
          monitor = Process.monitor(pid)
          state = %{state | trials: Map.put(state.trials, ref, monitor)}
          reply({:reply, {:ok, {:circuit_breaker, self(), ref}}, put_pass(state, ref, :trial)})
        else
          reply({:reply, {:error, :half_open, @trials_out_retry_ms}, state})
        end

      :open ->
        reply({:reply, {:error, :open, max(state.open_until - now(), 1)}, state})
    end
  end

  def handle_call(:info, _from, state) do
    now = now()
    state = half_open_when_due(state, now)

    info = %{
      state: state.state,
      failures: state.failures,
      open_ms: if(state.state == :open, do: max(state.open_until - now, 0), else: 0),
      trials: trial_count(state),
      settings: state.settings
    }

    reply({:reply, info, state})
  end

  @impl true
  def handle_cast({:report, {:closed, _ref} = ref, outcome}, state) do
    failure? = Gate.failure?(outcome, state.settings.on)
    reply({:noreply, reported(state, :closed, ref, failure?)})
  end

  def handle_cast({:report, ref, outcome}, state) do
    case Map.pop(state.passes, ref) do
      {nil, _passes} ->
        reply({:noreply, state})

      {:held, passes} ->
        state = %{drop_trial(state, ref) | passes: passes}
        failure? = Gate.failure?(outcome, state.settings.on)
        reply({:noreply, reported(state, :closed, ref, failure?)})

      {kind, passes} ->
        state = %{state | passes: passes}
        failure? = Gate.failure?(outcome, state.settings.on)
        reply({:noreply, reported(state, kind, ref, failure?)})
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.trials, fn {_ref, m} -> m == monitor end) do
      nil ->
        reply({:noreply, state})

      {ref, _m} ->
        reply(
          {:noreply,
           %{state | trials: Map.delete(state.trials, ref), passes: Map.delete(state.passes, ref)}}
        )
    end
  end

  def handle_info(:timeout, state) do
    idle? = state.state == :closed and state.failures == 0 and state.passes == %{}
    if idle?, do: {:stop, :normal, state}, else: reply({:noreply, state})
  end

  # ── states ─────────────────────────────────────────────────────────────

  # A call that was not sent counts as neither: a trial gives its place back.
  defp reported(state, :trial, ref, nil), do: drop_trial(state, ref)
  defp reported(state, :closed, _ref, nil), do: state

  defp reported(state, :closed, _ref, false), do: %{state | failures: 0}

  defp reported(%{state: :closed} = state, :closed, _ref, true) do
    failures = state.failures + 1

    if failures >= state.settings.failures,
      do: open(%{state | failures: failures}, "#{failures} failures in a row"),
      else: %{state | failures: failures}
  end

  # A failure reported after the circuit opened (a call that was already
  # out) changes nothing.
  defp reported(state, :closed, _ref, true), do: state

  defp reported(state, :trial, ref, false) do
    state = drop_trial(state, ref)
    if state.state == :half_open, do: close(state), else: state
  end

  defp reported(state, :trial, ref, true) do
    state = drop_trial(state, ref)
    if state.state == :half_open, do: open(state, "a trial call failed"), else: state
  end

  defp drop_trial(state, ref) do
    case Map.pop(state.trials, ref) do
      {nil, _trials} ->
        state

      {monitor, trials} ->
        Process.demonitor(monitor, [:flush])
        %{state | trials: trials}
    end
  end

  defp open(state, why) do
    Logger.warning(
      "[CircuitBreaker] #{state.name} (#{where(state)}) opened for #{state.settings.open_ms} ms: #{why}"
    )

    state
    |> changed(:open)
    |> Map.merge(%{open_until: now() + state.settings.open_ms, failures: 0})
  end

  defp close(state) do
    Logger.info("[CircuitBreaker] #{state.name} (#{where(state)}) closed")
    state |> changed(:closed) |> Map.merge(%{open_until: nil, failures: 0})
  end

  defp half_open_when_due(%{state: :open, open_until: until} = state, now) when now >= until do
    Logger.info("[CircuitBreaker] #{state.name} (#{where(state)}) half open")
    changed(state, :half_open)
  end

  defp half_open_when_due(state, _now), do: state

  defp changed(state, to) do
    :telemetry.execute(
      [:alternera, :pipelines, :circuit_breaker, :state],
      %{count: 1},
      %{
        tenant_id: state.tenant_id,
        environment_id: state.environment_id,
        name: state.name,
        from: state.state,
        to: to
      }
    )

    %{state | state: to}
  end

  defp put_pass(state, ref, kind), do: %{state | passes: Map.put(state.passes, ref, kind)}

  # `trials` monitors the owners of trial and held passes; the trials are
  # the ones `passes` marks so.
  defp trial_count(state), do: Enum.count(state.passes, fn {_ref, kind} -> kind == :trial end)

  defp reply({:noreply, state}), do: {:noreply, state, @idle_ms}
  defp reply({:reply, value, state}), do: {:reply, value, state, @idle_ms}

  defp now, do: System.monotonic_time(:millisecond)

  # Whose state it is, for a log line.
  defp where(%{environment_id: nil} = state), do: "tenant #{state.tenant_id}"

  defp where(state),
    do: "tenant #{state.tenant_id}, environment #{state.environment_id}"
end
