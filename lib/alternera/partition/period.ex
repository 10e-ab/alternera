defmodule Alternera.Partition.Period do
  @moduledoc """
  Represents a time period for partition management.

  A Period encapsulates an interval type (:hour, :day, :week, :month) with its
  bounds. It replaces the `{year, week}` tuple used throughout the partition
  system, enabling hour, day and month partitions alongside weekly ones.

  ## Bounds

  `start_at` (inclusive) and `end_at` (exclusive) are the period's bounds, as
  UTC instants; partition bounds, expiry and ordering go by them.

  `start_date` and `end_date` are the days the period touches, `end_date`
  exclusive. For a day, week or month they say the same as the instants. An
  hour lies inside one day, so its dates are that day and the next: never
  take them for the hour's bounds.

  ## Naming Convention
  - Hour:  `h2026031605` (05:00 to 06:00 UTC)
  - Day:   `d20260316`
  - Week:  `2026w11`
  - Month: `m202603`

  ## Storage Paths
  - Hour:  `{tenant_id}/{subdir}/h2026031605/`
  - Day:   `{tenant_id}/{subdir}/d20260316/`
  - Week:  `{tenant_id}/{subdir}/2026w11/`
  - Month: `{tenant_id}/{subdir}/m202603/`
  """

  @type interval :: :hour | :day | :week | :month

  @type t :: %__MODULE__{
          interval: interval(),
          start_date: Date.t(),
          end_date: Date.t(),
          start_at: DateTime.t(),
          end_at: DateTime.t()
        }

  @enforce_keys [:interval, :start_date, :end_date, :start_at, :end_at]
  defstruct [:interval, :start_date, :end_date, :start_at, :end_at]

  @intervals [:hour, :day, :week, :month]

  @doc "Every interval, shortest first."
  @spec intervals() :: [interval()]
  def intervals, do: @intervals

  @doc """
  A retention counted in one interval as the number of another that keeps at
  least as much, a month taken as 30 days: 4 weeks are 672 hours, 10 days are
  2 weeks. 0 keeps forever in every interval.
  """
  @spec convert_retention(non_neg_integer(), interval(), interval()) :: non_neg_integer()
  def convert_retention(value, interval, interval), do: value
  def convert_retention(0, _from, _to), do: 0
  def convert_retention(value, from, to), do: ceil(value * hours(from) / hours(to))

  defp hours(:hour), do: 1
  defp hours(:day), do: 24
  defp hours(:week), do: 168
  defp hours(:month), do: 720

  @doc """
  Creates a new Period.

  An hour is given by any instant in it.

  ## Examples

      iex> Period.new(:hour, ~U[2026-03-16 05:42:10Z])
      %Period{interval: :hour, start_at: ~U[2026-03-16 05:00:00Z], end_at: ~U[2026-03-16 06:00:00Z]}

      iex> Period.new(:day, ~D[2026-03-16])
      %Period{interval: :day, start_date: ~D[2026-03-16], end_date: ~D[2026-03-17]}

      iex> Period.new(:week, {2026, 11})
      %Period{interval: :week, start_date: ~D[2026-03-09], end_date: ~D[2026-03-16]}

      iex> Period.new(:month, {2026, 3})
      %Period{interval: :month, start_date: ~D[2026-03-01], end_date: ~D[2026-04-01]}
  """
  @spec new(:hour, DateTime.t()) :: t()
  def new(:hour, %DateTime{} = instant) do
    start_at = start_of_hour(instant)
    date = DateTime.to_date(start_at)

    %__MODULE__{
      interval: :hour,
      start_date: date,
      end_date: Date.add(date, 1),
      start_at: start_at,
      end_at: DateTime.add(start_at, 1, :hour)
    }
  end

  @spec new(:day, Date.t()) :: t()
  def new(:day, %Date{} = date), do: whole_days(:day, date, Date.add(date, 1))

  @spec new(:week, {integer(), integer()}) :: t()
  def new(:week, {year, week}) when is_integer(year) and is_integer(week) do
    start_date = week_start_date(year, week)
    whole_days(:week, start_date, Date.add(start_date, 7))
  end

  @spec new(:month, {integer(), integer()}) :: t()
  def new(:month, {year, month}) when is_integer(year) and is_integer(month) do
    start_date = Date.new!(year, month, 1)
    whole_days(:month, start_date, start_date |> Date.end_of_month() |> Date.add(1))
  end

  defp whole_days(interval, start_date, end_date) do
    %__MODULE__{
      interval: interval,
      start_date: start_date,
      end_date: end_date,
      start_at: midnight(start_date),
      end_at: midnight(end_date)
    }
  end

  defp midnight(date), do: DateTime.new!(date, ~T[00:00:00], "Etc/UTC")

  defp start_of_hour(%DateTime{} = instant) do
    seconds = DateTime.to_unix(instant)
    DateTime.from_unix!(seconds - Integer.mod(seconds, 3600))
  end

  @doc """
  Determines which period a date falls in for a given interval. A date does
  not name an hour; for that, see `from_datetime/2`.

  ## Examples

      iex> Period.from_date(:day, ~D[2026-03-16])
      %Period{interval: :day, start_date: ~D[2026-03-16], end_date: ~D[2026-03-17]}

      iex> Period.from_date(:week, ~D[2026-03-11])
      %Period{interval: :week, start_date: ~D[2026-03-09], end_date: ~D[2026-03-16]}

      iex> Period.from_date(:month, ~D[2026-03-16])
      %Period{interval: :month, start_date: ~D[2026-03-01], end_date: ~D[2026-04-01]}
  """
  @spec from_date(:day | :week | :month, Date.t()) :: t()
  def from_date(:day, %Date{} = date), do: new(:day, date)

  def from_date(:week, %Date{} = date) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(date))
    new(:week, {year, week})
  end

  def from_date(:month, %Date{} = date) do
    new(:month, {date.year, date.month})
  end

  @doc """
  Determines which period a UTC instant falls in for a given interval.

  ## Examples

      iex> Period.from_datetime(:hour, ~U[2026-03-16 05:42:10Z])
      %Period{interval: :hour, start_at: ~U[2026-03-16 05:00:00Z], ...}
  """
  @spec from_datetime(interval(), DateTime.t()) :: t()
  def from_datetime(:hour, %DateTime{} = instant), do: new(:hour, instant)

  def from_datetime(interval, %DateTime{} = instant),
    do: from_date(interval, DateTime.to_date(instant))

  @doc """
  Returns the current period for an interval.
  """
  @spec current(interval()) :: t()
  def current(interval), do: from_datetime(interval, DateTime.utc_now())

  @doc """
  Advances a period forward (positive) or backward (negative) by N intervals.

  ## Examples

      iex> period = Period.new(:day, ~D[2026-03-16])
      iex> Period.advance(period, 1)
      %Period{interval: :day, start_date: ~D[2026-03-17], end_date: ~D[2026-03-18]}

      iex> period = Period.new(:week, {2026, 11})
      iex> Period.advance(period, -1)
      %Period{interval: :week, ...}

      iex> period = Period.new(:month, {2026, 3})
      iex> Period.advance(period, 2)
      %Period{interval: :month, start_date: ~D[2026-05-01], end_date: ~D[2026-06-01]}
  """
  @spec advance(t(), integer()) :: t()
  def advance(%__MODULE__{interval: :hour, start_at: start}, n) do
    new(:hour, DateTime.add(start, n, :hour))
  end

  def advance(%__MODULE__{interval: :day, start_date: start}, n) do
    new(:day, Date.add(start, n))
  end

  def advance(%__MODULE__{interval: :week, start_date: start}, n) do
    new_start = Date.add(start, n * 7)
    {year, week} = :calendar.iso_week_number(Date.to_erl(new_start))
    new(:week, {year, week})
  end

  def advance(%__MODULE__{interval: :month, start_date: start}, n) do
    total_months = start.year * 12 + (start.month - 1) + n
    new_year = div(total_months, 12)
    new_month = rem(total_months, 12) + 1
    new(:month, {new_year, new_month})
  end

  @doc """
  Returns the naming suffix for this period.

  ## Examples

      iex> Period.name_suffix(Period.new(:hour, ~U[2026-03-16 05:00:00Z]))
      "h2026031605"

      iex> Period.name_suffix(Period.new(:day, ~D[2026-03-16]))
      "d20260316"

      iex> Period.name_suffix(Period.new(:week, {2026, 11}))
      "2026w11"

      iex> Period.name_suffix(Period.new(:month, {2026, 3}))
      "m202603"
  """
  @spec name_suffix(t()) :: String.t()
  def name_suffix(%__MODULE__{interval: :hour, start_at: start}) do
    "h#{Calendar.strftime(start, "%Y%m%d%H")}"
  end

  def name_suffix(%__MODULE__{interval: :day, start_date: date}) do
    "d#{Calendar.strftime(date, "%Y%m%d")}"
  end

  def name_suffix(%__MODULE__{interval: :week, start_date: start}) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(start))
    "#{year}w#{String.pad_leading(Integer.to_string(week), 2, "0")}"
  end

  def name_suffix(%__MODULE__{interval: :month, start_date: date}) do
    "m#{Calendar.strftime(date, "%Y%m")}"
  end

  @doc """
  Returns `{start_at, end_at}` for SQL `FOR VALUES FROM ... TO ...`.
  """
  @spec time_range(t()) :: {DateTime.t(), DateTime.t()}
  def time_range(%__MODULE__{start_at: start_at, end_at: end_at}), do: {start_at, end_at}

  @doc """
  Returns true if this period is expired based on retention value and interval.

  A period is expired when it ends at or before the cutoff
  (`retention_cutoff_at/3`).

  The retention value is interpreted based on the interval:
  - `:hour` — retention value is in hours, cutoff = start of this hour - value hours
  - `:day` — retention value is in days, cutoff = today - value days
  - `:week` — retention value is in weeks, cutoff = today - (value * 7) days
  - `:month` — retention value is in months, cutoff = today - value calendar months

  The 2-arity version assumes weeks for backward compatibility.
  """
  @spec expired?(t(), integer(), interval()) :: boolean()
  def expired?(%__MODULE__{} = period, retention_value, interval)
      when is_integer(retention_value) and is_atom(interval) do
    not DateTime.after?(period.end_at, retention_cutoff_at(retention_value, interval))
  end

  @spec expired?(t(), integer()) :: boolean()
  def expired?(%__MODULE__{} = period, retention_weeks)
      when is_integer(retention_weeks) do
    expired?(period, retention_weeks, :week)
  end

  @doc """
  The instant a period must have ended by to be expired: `retention_value`
  intervals before the start of today, or for `:hour` before the start of the
  current hour.
  """
  @spec retention_cutoff_at(integer(), interval(), DateTime.t()) :: DateTime.t()
  def retention_cutoff_at(retention_value, interval, now \\ DateTime.utc_now())

  def retention_cutoff_at(retention_value, :hour, now),
    do: now |> start_of_hour() |> DateTime.add(-retention_value, :hour)

  def retention_cutoff_at(retention_value, interval, now) do
    today = DateTime.to_date(now)

    midnight(
      case interval do
        :day -> Date.add(today, -retention_value)
        :week -> Date.add(today, -(retention_value * 7))
        :month -> months_ago(today, retention_value)
      end
    )
  end

  defp months_ago(date, n) do
    total_months = date.year * 12 + (date.month - 1) - n
    new_year = div(total_months, 12)
    new_month = rem(total_months, 12) + 1
    max_day = Calendar.ISO.days_in_month(new_year, new_month)
    day = min(date.day, max_day)
    Date.new!(new_year, new_month, day)
  end

  @doc """
  Compares two periods by when they start.

  Returns `:lt`, `:eq`, or `:gt`.
  """
  @spec compare(t(), t()) :: :lt | :eq | :gt
  def compare(%__MODULE__{start_at: a}, %__MODULE__{start_at: b}), do: DateTime.compare(a, b)

  @doc """
  The periods that fill `from` to `to`, two hour boundaries: hours up to the
  first midnight, then whole days, then the hours left.

  This is what covers the time between the last hour partition of a tenant
  and the first partition of the longer interval it was changed to: a week
  starts on a Monday, and hours up to it could be 168 partitions.

  ## Examples

      iex> Period.fill(~U[2026-03-14 22:00:00Z], ~U[2026-03-16 00:00:00Z]) |> Enum.map(&Period.name_suffix/1)
      ["h2026031422", "h2026031423", "d20260315"]
  """
  @spec fill(DateTime.t(), DateTime.t()) :: [t()]
  def fill(%DateTime{} = from, %DateTime{} = to) do
    if DateTime.before?(from, to) do
      day = from_datetime(:day, from)
      whole_day? = DateTime.compare(day.start_at, from) == :eq

      period =
        if whole_day? and not DateTime.after?(day.end_at, to),
          do: day,
          else: new(:hour, from)

      [period | fill(period.end_at, to)]
    else
      []
    end
  end

  @doc """
  Returns a list of periods from current through N periods ahead.

  ## Examples

      iex> periods = Period.periods_ahead(:day, 3)
      iex> length(periods)
      4  # current + 3 ahead
  """
  @spec periods_ahead(interval(), non_neg_integer()) :: [t()]
  def periods_ahead(interval, count) when is_atom(interval) and is_integer(count) do
    current_period = current(interval)

    for offset <- 0..count do
      advance(current_period, offset)
    end
  end

  @doc """
  Returns the default number of periods to create ahead for each interval.

  Days, weeks and months target ~4 weeks of buffer. Four weeks of hours would
  be 672 partitions per table, so hours get two days: the maintenance worker
  runs every three hours and once more when a node starts
  (`Alternera.Workers.HourlyPartitionBoot`), so 15 runs in a row can be missed before
  a row finds no partition.
  - Hour: 48 periods
  - Day: 28 periods
  - Week: 4 periods
  - Month: 2 periods
  """
  @spec default_periods_ahead(interval()) :: non_neg_integer()
  def default_periods_ahead(:hour), do: 48
  def default_periods_ahead(:day), do: 28
  def default_periods_ahead(:week), do: 4
  def default_periods_ahead(:month), do: 2

  @doc """
  Parses a period name suffix back into a Period struct.

  ## Examples

      iex> Period.parse_suffix("h2026031605")
      {:ok, %Period{interval: :hour, ...}}

      iex> Period.parse_suffix("d20260316")
      {:ok, %Period{interval: :day, ...}}

      iex> Period.parse_suffix("2026w11")
      {:ok, %Period{interval: :week, ...}}

      iex> Period.parse_suffix("m202603")
      {:ok, %Period{interval: :month, ...}}
  """
  @spec parse_suffix(String.t()) :: {:ok, t()} | :error
  def parse_suffix(<<"h", day::binary-size(8), hour_str::binary-size(2)>>) do
    with {:ok, %__MODULE__{start_date: date}} <- parse_suffix("d" <> day),
         {hour, ""} <- Integer.parse(hour_str),
         {:ok, time} <- Time.new(hour, 0, 0) do
      {:ok, new(:hour, DateTime.new!(date, time, "Etc/UTC"))}
    else
      _ -> :error
    end
  end

  def parse_suffix("d" <> rest) when byte_size(rest) == 8 do
    with {year, ""} <- Integer.parse(binary_part(rest, 0, 4)),
         {month, ""} <- Integer.parse(binary_part(rest, 4, 2)),
         {day, ""} <- Integer.parse(binary_part(rest, 6, 2)),
         {:ok, date} <- Date.new(year, month, day) do
      {:ok, new(:day, date)}
    else
      _ -> :error
    end
  end

  def parse_suffix(<<year_str::binary-size(4), "w", week_str::binary-size(2)>>) do
    with {year, ""} <- Integer.parse(year_str),
         {week, ""} <- Integer.parse(week_str),
         true <- week >= 1 and week <= 53 do
      {:ok, new(:week, {year, week})}
    else
      _ -> :error
    end
  end

  def parse_suffix("m" <> rest) when byte_size(rest) == 6 do
    with {year, ""} <- Integer.parse(binary_part(rest, 0, 4)),
         {month, ""} <- Integer.parse(binary_part(rest, 4, 2)),
         true <- month >= 1 and month <= 12 do
      {:ok, new(:month, {year, month})}
    else
      _ -> :error
    end
  end

  def parse_suffix(_), do: :error

  @doc """
  Extracts {year, week} from a week period for backward compatibility.

  Returns nil for non-week periods.
  """
  @spec to_year_week(t()) :: {integer(), integer()} | nil
  def to_year_week(%__MODULE__{interval: :week, start_date: start}) do
    :calendar.iso_week_number(Date.to_erl(start))
  end

  def to_year_week(_), do: nil

  # ISO week start date calculation (Monday)
  defp week_start_date(year, week) do
    jan4 = Date.new!(year, 1, 4)
    day_of_week = Date.day_of_week(jan4)
    week1_monday = Date.add(jan4, 1 - day_of_week)
    Date.add(week1_monday, (week - 1) * 7)
  end
end
