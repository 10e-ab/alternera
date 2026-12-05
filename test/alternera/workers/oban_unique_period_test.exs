defmodule Alternera.Workers.ObanUniquePeriodTest do
  @moduledoc """
  Oban's `unique: [period: _]` is SECONDS when given a bare integer. Passing a
  `:timer.*` helper hands it milliseconds, which it reads as seconds —
  `:timer.hours(20)` becomes ~833 days — and because the default unique states
  include `:completed`, every cron insert after the first is silently deduped
  against the finished run until the Pruner ages it out.

  The `{value, unit}` tuple form cannot be misread and is preferred, but it can
  still express a window longer than the schedule, so this checks the resolved
  seconds for both forms rather than only rejecting the millisecond idiom.

  It fails silently: the worker still compiles, the cron entry still looks
  right, and nothing errors. `CertificateExpiryChecker` shipped that way and ran
  ONCE in a month on a 4-hourly schedule, so certificate expiry warnings were
  effectively off with no signal anywhere. Four workers had it before this test
  existed; the idiom spread by copy-paste.

  This guards the whole repo rather than any one worker, because the next
  instance will be a copy of an existing worker.
  """
  use ExUnit.Case, async: true

  # A day of seconds. Every legitimate period here is minutes-to-hours; any
  # millisecond value large enough to be a real duration lands far above this.
  @max_sane_period_seconds 86_400

  defp oban_workers do
    {:ok, modules} = :application.get_key(:alternera, :modules)

    Enum.filter(modules, fn module ->
      Code.ensure_loaded?(module) and function_exported?(module, :__opts__, 0) and
        Oban.Worker in (module.module_info(:attributes)[:behaviour] || [])
    end)
  end

  test "every Oban worker declares its unique period in seconds" do
    assert oban_workers() != [], "found no Oban workers — the discovery above is broken"

    offenders =
      for worker <- oban_workers(),
          period = get_in(worker.__opts__(), [:unique, :period]),
          # `:infinity` cannot be a millisecond slip, and a worker that
          # names it limits its states to the waiting ones.
          period not in [nil, :infinity],
          seconds = Oban.Period.to_seconds(period),
          is_integer(seconds) and seconds > @max_sane_period_seconds do
        {worker, period, Float.round(seconds / 86_400, 1)}
      end

    assert offenders == [],
           """
           These workers declare a unique period longer than a day. With a bare
           integer that almost always means milliseconds (a `:timer.*` helper)
           reached an argument Oban reads as seconds. Each would dedupe its cron
           inserts against completed history for the stated number of days:

           #{Enum.map_join(offenders, "\n", fn {w, p, days} -> "  #{inspect(w)}: #{p} (#{days} days)" end)}
           """
  end
end
