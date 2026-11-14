defmodule AlterneraProxy.Pipelines.Schedules.Timing do
  @moduledoc """
  When a cron or interval schedule runs next.

  A cron expression has five fields (minute hour day month weekday), or six
  with seconds first (`Crontab`'s extended form). Its times are read in the
  schedule's IANA time zone:

  - a local time that does not exist, on the day the clocks go forward, is
    skipped (the schedule goes on from the next time that does);
  - a local time that occurs twice, on the day they go back, runs once, at
    its first occurrence.

  A run that fell due while no node ran the schedule is not caught up:
  `next_cron/3` always answers a time after the one it is given.
  """

  alias Crontab.CronExpression
  alias Crontab.CronExpression.Parser
  alias Crontab.Scheduler

  # How many time-zone gaps `next_cron/3` steps over before it gives up.
  @gap_tries 4

  @doc "The expression parsed: five fields, or six with seconds first."
  @spec parse(String.t()) :: {:ok, CronExpression.t()} | {:error, String.t()}
  def parse(cron) when is_binary(cron) do
    trimmed = String.trim(cron)
    extended? = trimmed |> String.split(~r/\s+/, trim: true) |> length() == 6

    case Parser.parse(trimmed, extended?) do
      {:ok, expression} -> {:ok, expression}
      {:error, reason} -> {:error, "the cron expression does not parse: #{reason}"}
    end
  end

  def parse(_cron), do: {:error, "a cron schedule needs a cron expression"}

  @doc "`:ok` when `cron` parses and `timezone` exists, else the message saying why not."
  @spec check_cron(term(), term()) :: :ok | {:error, String.t()}
  def check_cron(cron, timezone) do
    with {:ok, _expression} <- parse(cron) do
      check_timezone(timezone)
    end
  end

  @doc "`:ok` when `timezone` is a time zone the database knows."
  @spec check_timezone(term()) :: :ok | {:error, String.t()}
  def check_timezone(timezone) when is_binary(timezone) do
    case DateTime.now(timezone) do
      {:ok, _now} -> :ok
      {:error, _reason} -> {:error, "#{inspect(timezone)} is not a time zone"}
    end
  end

  def check_timezone(_timezone), do: {:error, "a cron schedule needs a time zone"}

  @doc """
  The first time strictly after `since` (UTC) at which `expression` fires
  in `timezone`, in UTC; `:none` when it never does again.
  """
  @spec next_cron(CronExpression.t(), String.t(), DateTime.t()) :: {:ok, DateTime.t()} | :none
  def next_cron(%CronExpression{} = expression, timezone, %DateTime{} = since) do
    case DateTime.shift_zone(since, timezone) do
      {:ok, local} ->
        next_local(expression, timezone, start_after(expression, local), since, @gap_tries)

      {:error, _reason} ->
        :none
    end
  end

  @doc """
  The next `count` times after `since` (UTC) at which `cron` fires in
  `timezone`, in UTC: fewer when it stops firing, or the message saying why
  the expression or the zone is refused.
  """
  @spec next_crons(term(), term(), pos_integer(), DateTime.t()) ::
          {:ok, [DateTime.t()]} | {:error, String.t()}
  def next_crons(cron, timezone, count, %DateTime{} = since) when count > 0 do
    with {:ok, expression} <- parse(cron),
         :ok <- check_timezone(timezone) do
      times =
        Stream.unfold(since, fn after_time ->
          case next_cron(expression, timezone, after_time) do
            {:ok, at} -> {at, at}
            :none -> nil
          end
        end)

      {:ok, Enum.take(times, count)}
    end
  end

  # The first local time a match may be at: the next second, or for a
  # five-field expression the next minute.
  defp start_after(%CronExpression{extended: true}, local) do
    local |> DateTime.to_naive() |> NaiveDateTime.truncate(:second) |> NaiveDateTime.add(1)
  end

  defp start_after(%CronExpression{extended: false}, local) do
    naive = local |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
    naive |> NaiveDateTime.add(-naive.second) |> NaiveDateTime.add(60)
  end

  # A gap moves the walk past it; an ambiguous time whose first occurrence
  # has passed (the repeated hour, run once already) moves on to the next
  # local time, at most an hour of candidates. `tries` bounds the gaps.
  defp next_local(_expression, _timezone, _from, _after, 0), do: :none

  defp next_local(expression, timezone, from, since, tries) do
    case Scheduler.get_next_run_date(expression, from) do
      {:ok, naive} -> next_local_at(expression, timezone, naive, since, tries)
      _none -> :none
    end
  end

  defp next_local_at(expression, timezone, naive, since, tries) do
    next = NaiveDateTime.add(naive, 1)

    case DateTime.from_naive(naive, timezone) do
      {:ok, local} ->
        later_than(local, since, fn -> next_local(expression, timezone, next, since, tries) end)

      {:ambiguous, first, _second} ->
        later_than(first, since, fn -> next_local(expression, timezone, next, since, tries) end)

      # The whole gap is skipped at once: the walk goes on from the first
      # local time after it.
      {:gap, _before, first_after} ->
        next_local(expression, timezone, DateTime.to_naive(first_after), since, tries - 1)

      {:error, _reason} ->
        :none
    end
  end

  defp later_than(local, since, otherwise) do
    utc = DateTime.shift_zone!(local, "Etc/UTC")
    if DateTime.compare(utc, since) == :gt, do: {:ok, utc}, else: otherwise.()
  end
end
