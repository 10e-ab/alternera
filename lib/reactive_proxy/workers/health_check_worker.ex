defmodule ReactiveProxy.Workers.HealthCheckWorker do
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

  ## Streak state

  The consecutive-DEGRADED count lives in `:persistent_term`, per node. It is
  lost on restart, which is deliberate: a genuinely degraded dependency
  re-qualifies within two ticks (≤10 minutes), and the alternative — a durable
  streak — would keep a stale count across a deploy that fixed the problem.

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

  alias ReactiveProxy.Monitoring.HealthCheck
  alias ReactiveProxy.Monitoring.SystemNotifications

  @streak_key {__MODULE__, :streaks}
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
    streaks = streaks()

    updated =
      Enum.reduce(dependencies, streaks, fn {key, dependency}, acc ->
        reconcile(key, dependency, Map.get(acc, key, 0), acc)
      end)

    :persistent_term.put(@streak_key, updated)
    :ok
  end

  @doc """
  Drop the degraded-streak state. Used by tests; a no-op worth having in
  production too, since the streak is only ever an optimization over
  re-observing.
  """
  @spec reset_streaks() :: :ok
  def reset_streaks, do: :persistent_term.put(@streak_key, %{})

  defp reconcile(key, %{status: "DOWN"} = dependency, _streak, acc) do
    notify(key, dependency, :error, 0)
    Map.put(acc, key, 0)
  end

  defp reconcile(key, %{status: "DEGRADED"} = dependency, streak, acc) do
    streak = streak + 1

    if streak >= @degraded_streak_required do
      notify(key, dependency, :warning, streak)
    end

    Map.put(acc, key, streak)
  end

  defp reconcile(key, _dependency, streak, acc) do
    # Only reach for the DB when something might be there to clear: a healthy
    # node runs this 288 times a day and should not pay for a read each time.
    if streak > 0 or notified?(key) do
      SystemNotifications.resolve(reference(key))
    end

    Map.put(acc, key, 0)
  end

  defp notify(key, dependency, severity, streak) do
    SystemNotifications.upsert(
      reference(key),
      severity,
      title(key, dependency),
      message(key, dependency),
      link: @link,
      link_text: "View system notifications",
      metadata: %{
        "dependency" => to_string(key),
        "status" => dependency.status,
        "streak" => streak
      }
    )
  end

  # No copula: half these labels are plural ("Host resources", "Recording
  # buffers") and half singular, so "is"/"are" cannot both be right.
  defp title(key, %{status: "DOWN"}), do: "#{label(key)} down"
  defp title(key, _dependency), do: "#{label(key)} degraded"

  defp message(key, %{status: "DOWN"} = dependency) do
    "Health check reports #{label(key)} as DOWN#{detail(dependency)}. " <>
      "See GET /health for the full report."
  end

  defp message(key, dependency) do
    "Health check reports #{label(key)} as DEGRADED on #{@degraded_streak_required} " <>
      "consecutive checks#{detail(dependency)}. See GET /health for the full report."
  end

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

  defp streaks do
    :persistent_term.get(@streak_key, %{})
  end
end
