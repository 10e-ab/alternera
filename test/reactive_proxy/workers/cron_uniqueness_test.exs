defmodule ReactiveProxy.Workers.CronUniquenessTest do
  @moduledoc """
  Guards the unit trap in `unique: [period: ...]`.

  Oban reads a bare `:period` integer as SECONDS. Four cron workers passed
  `:timer.minutes/1` / `:timer.hours/1` instead — milliseconds — turning
  intended windows of 50-90 minutes into 35-62 DAY windows, and a 20-hour one
  into two years. Because Oban counts completed jobs inside the window, every
  cron insert after the first was silently swallowed: on the production
  instance these four schedules each ran exactly once, on the day they were
  deployed, and never again.

  Nothing surfaced it - no error, no discarded job, just an absent row. Hence
  this test.
  """
  use ExUnit.Case, async: true

  # {worker, cron interval in seconds}. The period must stay inside the tick
  # for workers deduped on completed jobs, or the completed run swallows the
  # next insert. Workers scoped to `states: :incomplete` only guard against an
  # overlapping run, so their window may exceed the tick.
  @hourly 3_600
  @cron_workers [
    {ReactiveProxy.Workers.TestStalenessChecker, @hourly},
    {ReactiveProxy.Workers.DataCleanupWorker, @hourly},
    {ReactiveProxy.Workers.PartitionMaintenanceWorker, 3 * @hourly},
    {ReactiveProxy.Workers.PartitionCleanupWorker, 3 * @hourly},
    {ReactiveProxy.Workers.ProbeScheduler, 60},
    {ReactiveProxy.Workers.ScenarioScheduler, 60},
    {ReactiveProxy.Workers.OrphanSweepWorker, 60},
    {ReactiveProxy.Workers.PassthroughStatsWorker, @hourly},
    {ReactiveProxy.Workers.CertificateExpiryChecker, 4 * @hourly},
    {ReactiveProxy.Workers.ApiKeyExpiryChecker, 4 * @hourly},
    {ReactiveProxy.Workers.LicenseExpiryChecker, 4 * @hourly},
    {ReactiveProxy.Observatory.ScheduleWorker, 60},
    {ReactiveProxy.Observatory.StuckRunCleanupWorker, 5 * 60},
    {ReactiveProxy.Workers.HealthCheckWorker, 5 * 60}
  ]

  # A day is far beyond any of these ticks, so anything above it is a unit
  # slip rather than a deliberate choice.
  @sanity_ceiling 24 * @hourly

  # The expiry checker deliberately throttles below its cron: the 4-hourly tick
  # is the retry cadence and one notification a day is enough, so ticks inside
  # the 20-hour window are meant to be dropped. Listed here rather than
  # silently passing, because it is a judgement rather than a rule.
  @intentional_throttle [ReactiveProxy.Workers.CertificateExpiryChecker]

  # The crontab lives behind `if config_env() != :test`, so it cannot be read
  # back from application env here — hence the table above. Scanning the source
  # keeps it honest: a new cron worker that nobody adds to @cron_workers would
  # otherwise be silently unguarded, which is how ApiKeyExpiryChecker shipped
  # outside this test.
  @crontab_source "config/runtime.exs"

  defp scheduled_workers do
    Regex.scan(~r/\{\s*(?:"[^"]*"|\w+),\s*(ReactiveProxy\.[\w.]+)\}/, File.read!(@crontab_source))
    |> Enum.map(fn [_, module] -> Module.concat([module]) end)
    |> Enum.uniq()
  end

  defp unique_config(worker) do
    %{} |> worker.new() |> Ecto.Changeset.get_change(:unique)
  end

  test "every worker in the crontab is covered by this test" do
    scheduled = scheduled_workers()
    assert scheduled != [], "found no crontab entries in #{@crontab_source} — the scan is broken"

    covered = Enum.map(@cron_workers, fn {worker, _interval} -> worker end)

    assert scheduled -- covered == [],
           """
           These workers are scheduled in #{@crontab_source} but missing from
           @cron_workers, so nothing checks their uniqueness window:

           #{Enum.map_join(scheduled -- covered, "\n", &"  #{inspect(&1)}")}
           """
  end

  describe "unique periods are seconds, not milliseconds" do
    for {worker, _interval} <- @cron_workers do
      test "#{inspect(worker)} declares a plausible window" do
        case unique_config(unquote(worker)) do
          nil ->
            :ok

          %{period: period} ->
            seconds = Oban.Period.to_seconds(period)

            assert seconds <= @sanity_ceiling,
                   "#{inspect(unquote(worker))} has a #{div(seconds, 86_400)}-day uniqueness " <>
                     "window. `:period` is in seconds - did a `:timer.*` value (milliseconds) " <>
                     "get passed in?"
        end
      end
    end

    for {worker, interval} <- @cron_workers, worker not in @intentional_throttle do
      test "#{inspect(worker)} does not swallow its own cron tick" do
        case unique_config(unquote(worker)) do
          nil ->
            :ok

          %{period: period} = config ->
            seconds = Oban.Period.to_seconds(period)
            states = Map.get(config, :states) || []

            # Deduping on completed jobs inside a window longer than the tick
            # means later inserts are dropped. Scoping to incomplete states is
            # the way to guard a long-running job without that side effect.
            incomplete_only? =
              states == :incomplete or
                (is_list(states) and :completed not in states and states != [])

            assert seconds < unquote(interval) or incomplete_only?,
                   "#{inspect(unquote(worker))} dedupes completed jobs for #{seconds}s but is " <>
                     "scheduled every #{unquote(interval)}s, so every tick inside the window is " <>
                     "silently dropped. Shorten the period or scope it to `states: :incomplete`."
        end
      end
    end
  end
end
