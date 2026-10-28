defmodule AlterneraProxy.Partition.Period do
  @moduledoc """
  Represents a time period for partition management.

  A Period encapsulates an interval type (:day, :week, :month) with its
  start and end dates. It replaces the `{year, week}` tuple used throughout
  the partition system, enabling day and month partitions alongside weekly ones.

  ## Naming Convention
  - Day:   `d20260316`
  - Week:  `2026w11`
  - Month: `m202603`

  ## Storage Paths
  - Day:   `{tenant_id}/{subdir}/d20260316/`
  - Week:  `{tenant_id}/{subdir}/2026w11/`
  - Month: `{tenant_id}/{subdir}/m202603/`
  """

  @type interval :: :day | :week | :month

  @type t :: %__MODULE__{
          interval: interval(),
          start_date: Date.t(),
          end_date: Date.t()
        }

  @enforce_keys [:interval, :start_date, :end_date]
  defstruct [:interval, :start_date, :end_date]

  @doc """
  Creates a new Period.

  ## Examples

      iex> Period.new(:day, ~D[2026-03-16])
      %Period{interval: :day, start_date: ~D[2026-03-16], end_date: ~D[2026-03-17]}

      iex> Period.new(:week, {2026, 11})
      %Period{interval: :week, start_date: ~D[2026-03-09], end_date: ~D[2026-03-16]}

      iex> Period.new(:month, {2026, 3})
      %Period{interval: :month, start_date: ~D[2026-03-01], end_date: ~D[2026-04-01]}
  """
  @spec new(:day, Date.t()) :: t()
  def new(:day, %Date{} = date) do
    %__MODULE__{
      interval: :day,
      start_date: date,
      end_date: Date.add(date, 1)
    }
  end

  @spec new(:week, {integer(), integer()}) :: t()
  def new(:week, {year, week}) when is_integer(year) and is_integer(week) do
    start_date = week_start_date(year, week)

    %__MODULE__{
      interval: :week,
      start_date: start_date,
      end_date: Date.add(start_date, 7)
    }
  end

  @spec new(:month, {integer(), integer()}) :: t()
  def new(:month, {year, month}) when is_integer(year) and is_integer(month) do
    start_date = Date.new!(year, month, 1)
    end_date = start_date |> Date.end_of_month() |> Date.add(1)

    %__MODULE__{
      interval: :month,
      start_date: start_date,
      end_date: end_date
    }
  end

  @doc """
  Determines which period a date falls in for a given interval.

  ## Examples

      iex> Period.from_date(:day, ~D[2026-03-16])
      %Period{interval: :day, start_date: ~D[2026-03-16], end_date: ~D[2026-03-17]}

      iex> Period.from_date(:week, ~D[2026-03-11])
      %Period{interval: :week, start_date: ~D[2026-03-09], end_date: ~D[2026-03-16]}

      iex> Period.from_date(:month, ~D[2026-03-16])
      %Period{interval: :month, start_date: ~D[2026-03-01], end_date: ~D[2026-04-01]}
  """
  @spec from_date(interval(), Date.t()) :: t()
  def from_date(:day, %Date{} = date), do: new(:day, date)

  def from_date(:week, %Date{} = date) do
    {year, week} = :calendar.iso_week_number(Date.to_erl(date))
    new(:week, {year, week})
  end

  def from_date(:month, %Date{} = date) do
    new(:month, {date.year, date.month})
  end

  @doc """
  Returns the current period for an interval.
  """
  @spec current(interval()) :: t()
  def current(interval) do
    from_date(interval, Date.utc_today())
  end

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

      iex> Period.name_suffix(Period.new(:day, ~D[2026-03-16]))
      "d20260316"

      iex> Period.name_suffix(Period.new(:week, {2026, 11}))
      "2026w11"

      iex> Period.name_suffix(Period.new(:month, {2026, 3}))
      "m202603"
  """
  @spec name_suffix(t()) :: String.t()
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
  Returns `{start_date, end_date}` for SQL `FOR VALUES FROM ... TO ...`.
  """
  @spec date_range(t()) :: {Date.t(), Date.t()}
  def date_range(%__MODULE__{start_date: start, end_date: end_date}) do
    {start, end_date}
  end

  @doc """
  Returns true if this period is expired based on retention value and interval.

  A period is expired when its end_date is on or before the cutoff date.

  The retention value is interpreted based on the interval:
  - `:day` — retention value is in days, cutoff = today - value days
  - `:week` — retention value is in weeks, cutoff = today - (value * 7) days
  - `:month` — retention value is in months, cutoff = today - value calendar months

  The 2-arity version assumes weeks for backward compatibility.
  """
  @spec expired?(t(), integer(), interval()) :: boolean()
  def expired?(%__MODULE__{} = period, retention_value, interval)
      when is_integer(retention_value) and is_atom(interval) do
    cutoff = retention_cutoff(retention_value, interval)
    Date.compare(period.end_date, cutoff) != :gt
  end

  @spec expired?(t(), integer()) :: boolean()
  def expired?(%__MODULE__{} = period, retention_weeks)
      when is_integer(retention_weeks) do
    expired?(period, retention_weeks, :week)
  end

  @doc """
  Returns the cutoff date for a given retention value and interval.
  """
  @spec retention_cutoff(integer(), interval()) :: Date.t()
  def retention_cutoff(retention_value, :day) do
    Date.add(Date.utc_today(), -retention_value)
  end

  def retention_cutoff(retention_value, :week) do
    Date.add(Date.utc_today(), -(retention_value * 7))
  end

  def retention_cutoff(retention_value, :month) do
    months_ago(Date.utc_today(), retention_value)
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
  Compares two periods by start_date.

  Returns `:lt`, `:eq`, or `:gt`.
  """
  @spec compare(t(), t()) :: :lt | :eq | :gt
  def compare(%__MODULE__{start_date: a}, %__MODULE__{start_date: b}) do
    Date.compare(a, b)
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

  Always targets ~4 weeks of buffer:
  - Day: 28 periods
  - Week: 4 periods
  - Month: 2 periods
  """
  @spec default_periods_ahead(interval()) :: non_neg_integer()
  def default_periods_ahead(:day), do: 28
  def default_periods_ahead(:week), do: 4
  def default_periods_ahead(:month), do: 2

  @doc """
  Parses a period name suffix back into a Period struct.

  ## Examples

      iex> Period.parse_suffix("d20260316")
      {:ok, %Period{interval: :day, ...}}

      iex> Period.parse_suffix("2026w11")
      {:ok, %Period{interval: :week, ...}}

      iex> Period.parse_suffix("m202603")
      {:ok, %Period{interval: :month, ...}}
  """
  @spec parse_suffix(String.t()) :: {:ok, t()} | :error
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
