defmodule AlterneraProxy.Workers.HealthCheckWorker do
  @moduledoc """
  Runs the node's own health check every 5 minutes and turns what it finds
  into operator notifications.

  `GET /health` has always been able to answer this question, but only when
  something asks it. On an installation without an external monitor pointed at
  that endpoint — which is most of them — a dead proxy listener or an
  unreachable database showed up nowhere an operator would look. This worker
  is the asker.

  ## When a finding becomes a notification

  * **DOWN** notifies immediately, at `:error`. A database that stopped
    answering or a listener that died is not something to sit on for two
    ticks.
  * **DEGRADED** notifies at `:warning` only after two consecutive
    observations. CPU load and queue depth wobble under normal traffic; one
    sample above a threshold is noise, and an alarm that fires during normal
    operation is one nobody reads.
  * **UP** clears the dependency's notification.

  Each dependency owns its reference (`system:health:<key>`), so they raise
  and clear independently — a recovered database does not silence a still-dead
  listener.

  ## Per-dependency state

  Each dependency's consecutive-DEGRADED count and whether it currently has a
  notification raised live in `:persistent_term`, per node. Remembering the
  latter is what keeps a healthy run free: a dependency that is healthy and
  was already known to be healthy costs no query at all, so a steady node does
  no database work here between incidents. Only the first run after a restart
  pays for a read per dependency, reconciling anything a previous run left
  behind.

  The state is lost on restart, which is deliberate: a genuinely degraded
  dependency re-qualifies within two ticks (≤10 minutes), and the alternative
  — a durable streak — would keep a stale count across a deploy that fixed the
  problem.

  In a multi-instance deployment Oban runs each tick on whichever node picks
  the job up, so a DEGRADED streak may take more than two ticks to accumulate
  on any single node. DOWN is unaffected. See `docs/SYSTEM_NOTIFICATIONS.md`.

  ## What this cannot report

  Notifications live in the main database. If *that* is what is down, the
  write fails and there is nowhere to record it — the failure is logged and
  `/up` plus `logs/error.log` remain the signal. `/health` still answers 503
  to external monitors.
  """

  # 240s < the 5-minute tick, so consecutive runs are never deduped away —
  # this window only guards against a slow run overlapping the next one.
  use Oban.Worker, queue: :maintenance, unique: [period: 240, states: :incomplete]

  alias AlterneraProxy.Monitoring.HealthCheck
  alias AlterneraProxy.Monitoring.SystemNotifications

  @state_key {__MODULE__, :dependency_state}
  @degraded_streak_required 2
  @ref_prefix "system:health:"
  @link "/admin?admin_tab=notifications"

  @impl Oban.Worker
  def perform(_job), do: run(HealthCheck.check())

  @doc """
  Reconcile notifications against one health-check result.

  Returns `:ok` whenever the run completed — a failing dependency is this
  worker's *output*, not a worker failure, and retrying the job would not fix
  a full disk. Only a check that could not run at all is an error, so Oban's
  retry semantics track the worker's health rather than the system's.
  """
  @spec run(HealthCheck.result()) :: :ok
  def run(%{dependencies: dependencies}) do
    state = state()

    updated =
      Enum.reduce(dependencies, state, fn {key, dependency}, acc ->
        Map.put(acc, key, reconcile(key, dependency, Map.get(acc, key)))
      end)

    :persistent_term.put(@state_key, updated)
    :ok
  end

  @doc """
  Drop the per-dependency streak and raised state. Used by tests; a no-op
  worth having in production too, since both are only ever an optimization
  over re-observing.
  """
  @spec reset_streaks() :: :ok
  def reset_streaks, do: :persistent_term.put(@state_key, %{})

  defp reconcile(key, %{status: "DOWN"} = dependency, previous) do
    {raised?, message} = notify(key, dependency, :error, 0, previous)
    %{streak: 0, raised?: raised?, message: message}
  end

  defp reconcile(key, %{status: "DEGRADED"} = dependency, previous) do
    streak = streak(previous) + 1
    already_raised? = raised?(previous, key)

    # The debounce exists to avoid raising a NEW notification for transient
    # pressure — not to leave a stale one standing. A dependency that was
    # DOWN and is now merely DEGRADED has improved, so its notification is
    # refreshed at once; otherwise the banner would keep saying "down" for
    # another tick about a condition that had already recovered to degraded.
    if streak >= @degraded_streak_required or already_raised? do
      {raised?, message} = notify(key, dependency, :warning, streak, previous)
      %{streak: streak, raised?: raised?, message: message}
    else
      %{streak: streak, raised?: already_raised?, message: message(previous)}
    end
  end

  defp reconcile(key, _dependency, previous) do
    # Zero DB work for a dependency that is healthy and was already known to
    # be healthy — which is nearly every dependency on nearly every one of the
    # 288 runs a day. `raised?` is remembered rather than re-read; only the
    # first run after a restart, when nothing is remembered, pays for the read
    # that reconciles a notification left by the previous run.
    # A clear that failed is remembered as still-raised, for the same reason
    # `notify/5` keeps the previous state: the guard above is what decides
    # whether to try again, so recording a write that did not land would
    # retire the retry and leave a stale DOWN standing over a dependency that
    # has actually recovered.
    if raised?(previous, key) and SystemNotifications.resolve(reference(key)) == :error do
      %{streak: 0, raised?: true, message: message(previous)}
    else
      %{streak: 0, raised?: false, message: nil}
    end
  end

  defp streak(nil), do: 0
  defp streak(%{streak: streak}), do: streak

  # Unknown (first run after a restart) falls back to one read; after that the
  # remembered flag answers it.
  defp raised?(nil, key), do: notified?(key)
  defp raised?(%{raised?: raised?}, _key), do: raised?

  # Returns the state to remember: whether a notification now stands, and the
  # rendered message so the next tick can tell whether anything an operator
  # reads has changed. An outage that persists for hours would otherwise pay a
  # write every five minutes to restate itself — the churn `SocketMonitor`
  # avoids with its own `last_message`.
  #
  # The memory is this node's, the notification the installation's: on a
  # cluster another node that finds the dependency healthy resolves it (the
  # healthy clause above), and a node that trusted its memory alone would then
  # never raise it again while its message stayed the same. So an unchanged
  # message still reads whether the notification stands, and writes when it
  # does not: one read a tick while a dependency is unhealthy, none while it
  # is healthy.
  #
  # A failed write remembers the PREVIOUS state, never the one it tried to
  # reach. Caching the intent instead would make the next tick's dedup guard
  # skip the retry, so one transient failure — likely at exactly the moment
  # the database is the thing degrading — would silence the incident for the
  # life of the node, or until the message text happened to change.
  # `:acknowledged` does count as written: the row exists and the operator
  # silenced it, so retrying every tick would achieve nothing.
  defp notify(key, dependency, severity, streak, previous) do
    rendered = message(key, dependency, streak)

    if rendered == message(previous) and raised?(previous, key) and notified?(key) do
      {true, rendered}
    else
      result =
        SystemNotifications.upsert(
          reference(key),
          severity,
          title(key, dependency),
          rendered,
          link: @link,
          link_text: "View system notifications",
          metadata: %{
            "dependency" => to_string(key),
            "status" => dependency.status,
            "streak" => streak,
            # Several of these dependencies are facts about ONE node — the
            # listener process, this BEAM's memory, this node's ETS buffers —
            # but the reference they are filed under is installation-wide.
            # Recording the observer is the difference between "the listener
            # is down" and "the listener was down on the node that ran the
            # check". See the multi-instance section of
            # docs/SYSTEM_NOTIFICATIONS.md.
            "node" => to_string(Node.self())
          }
        )

      case result do
        :error -> {raised?(previous, key), message(previous)}
        _written -> {true, rendered}
      end
    end
  end

  defp message(nil), do: nil
  defp message(%{message: message}), do: message

  # No copula: half these labels are plural ("Host resources", "Recording
  # buffers") and half singular, so "is"/"are" cannot both be right.
  defp title(key, %{status: "DOWN"}), do: "#{label(key)} down"
  defp title(key, _dependency), do: "#{label(key)} degraded"

  defp message(key, %{status: "DOWN"} = dependency, _streak) do
    "Health check reports #{label(key)} as DOWN#{detail(dependency)}. " <>
      "See GET /health for the full report."
  end

  # The real observation count, not the threshold. A dependency that improved
  # from DOWN to DEGRADED is refreshed on its FIRST degraded observation, so
  # rendering the configured minimum would tell the operator two consecutive
  # checks had been seen when only one had.
  defp message(key, dependency, streak) do
    "Health check reports #{label(key)} as DEGRADED on #{checks(streak)}" <>
      "#{detail(dependency)}. See GET /health for the full report."
  end

  defp checks(1), do: "1 check"
  defp checks(streak), do: "#{streak} consecutive checks"

  # The dependency's own error string when it has one — it is the difference
  # between "Oban is down" and "Oban is down: connection refused".
  defp detail(%{error: error}) when is_binary(error), do: ": #{error}"
  defp detail(_dependency), do: ""

  defp label(:database), do: "Database"
  defp label(:os), do: "Host resources"
  defp label(:beam), do: "BEAM runtime"
  defp label(:oban), do: "Background jobs"
  defp label(:proxy_listener), do: "Proxy listener"
  defp label(:recording_buffers), do: "Recording buffers"
  defp label(key), do: key |> to_string() |> String.replace("_", " ") |> String.capitalize()

  # Active only: a row already marked resolved is history, and re-resolving it
  # would broadcast a change nobody made.
  defp notified?(key) do
    SystemNotifications.fetch_active(reference(key)) != nil
  end

  defp reference(key), do: @ref_prefix <> to_string(key)

  defp state do
    :persistent_term.get(@state_key, %{})
  end
end
