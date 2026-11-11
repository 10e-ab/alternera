defmodule AlterneraProxy.Plugins.Script.LuaOs do
  @moduledoc """
  The `os` table of a script's Lua state: Lua 5.3's four clock and date
  functions, and nothing else of `os`. The sandbox removes Luerl's whole
  `os` (`Script.Lua.removed_globals/0`), whose `execute`, `exit`,
  `getenv`, `remove`, `rename` and `tmpname` reach the node; this table
  takes its place, in pipeline Script steps and mock response scripts
  alike:

      os.time()               -- Unix seconds now, an integer
      os.time({year = 2026, month = 11, day = 8, hour = 0})
                              -- those fields as Unix seconds
      os.date(fmt [, t])      -- t (Unix seconds, default now) as text by
                              -- strftime's fmt, default "%c"
      os.date("*t" [, t])     -- t as a table: year, month, day, hour,
                              -- min, sec, wday, yday, isdst
      os.difftime(t2 [, t1])  -- t2 - t1, a float
      os.clock()              -- seconds, a float, for timing a span

  Time is UTC everywhere, as `now()` is, so a script gives the same answer
  on every node: `os.date` reads a format with or without Lua's leading
  `!` the same way, and `os.time` takes its table as a UTC time.

  It is written here, not taken from Luerl: Luerl 1.5.1's `os.date` uses
  the node's local time, writes a leading `!` into the text, gives `%W`
  the ISO week and `*t` no `yday`, and its `os.time` returns a float.

  Where it departs from Lua 5.3: a fractional time is rounded down where
  Lua refuses it (`os.date("%F", now("ms") / 1000)` works); `os.time`
  reads a field given as integer text, as Lua does, but does not write the
  normalised fields back into the table; `os.clock` is the wall time since
  the node started, not CPU time; `%Z` is `UTC` and `%z` `+0000`. Formats
  are the C locale's (English names, `%c` as `Sun Nov  8 12:00:00 2026`),
  and a conversion Lua 5.3 does not accept is an error naming it.
  """

  # 1970-01-01 in Gregorian days, `:calendar`'s count.
  @epoch_days 719_528

  @day_names ~w(Monday Tuesday Wednesday Thursday Friday Saturday Sunday)
  @month_names ~w(January February March April May June July August September October November December)

  # What may follow %E and %O: C99's list, as Lua 5.3 checks it.
  @e_modified ~c"cCxXyY"
  @o_modified ~c"deHImMSuUVwWy"

  @doc "Sets `os` in a prepared state to the four functions."
  @spec install(tuple()) :: tuple()
  def install(st) do
    {entries, st} =
      Enum.map_reduce(
        [
          {"clock", &__MODULE__.lua_clock/2},
          {"date", &__MODULE__.lua_date/2},
          {"difftime", &__MODULE__.lua_difftime/2},
          {"time", &__MODULE__.lua_time/2}
        ],
        st,
        fn {name, fun}, st ->
          {value, st} = :luerl.encode(fun, st)
          {{name, value}, st}
        end
      )

    {os, st} = :luerl_heap.alloc_table(entries, st)
    {:ok, st} = :luerl.set_table_keys(["os"], os, st)
    st
  end

  # -- the Lua functions ----------------------------------------------------

  @doc false
  def lua_time([], st), do: {[System.system_time(:second)], st}
  def lua_time([nil | _rest], st), do: lua_time([], st)

  def lua_time([{:tref, _} = table | _rest], st) do
    fields = table |> :luerl.decode(st) |> Map.new()

    with {:ok, year} <- field(fields, "year", nil),
         {:ok, month} <- field(fields, "month", nil),
         {:ok, day} <- field(fields, "day", nil),
         {:ok, hour} <- field(fields, "hour", 12),
         {:ok, min} <- field(fields, "min", 0),
         {:ok, sec} <- field(fields, "sec", 0),
         {:ok, seconds} <- unix(year, month, day, hour * 3600 + min * 60 + sec) do
      {[seconds], st}
    else
      {:error, message} -> lua_error("os.time: #{message}", st)
    end
  end

  def lua_time(_args, st), do: lua_error("os.time: expects nothing or a date table", st)

  @doc false
  def lua_date([], st), do: lua_date(["%c"], st)
  def lua_date([nil | rest], st), do: lua_date(["%c" | rest], st)

  def lua_date([format | rest], st) when is_binary(format) do
    format = String.replace_prefix(format, "!", "")

    with {:ok, seconds} <- seconds(rest),
         {:ok, datetime} <- datetime(seconds) do
      case format do
        "*t" ->
          {table, st} = :luerl.encode(fields(datetime), st)
          {[table], st}

        format ->
          case strftime(format, datetime) do
            {:ok, text} -> {[text], st}
            {:error, message} -> lua_error("os.date: #{message}", st)
          end
      end
    else
      {:error, message} -> lua_error("os.date: #{message}", st)
    end
  end

  def lua_date(_args, st), do: lua_error("os.date: the format must be text", st)

  @doc false
  def lua_difftime([t2], st), do: lua_difftime([t2, 0], st)
  def lua_difftime([t2, nil | rest], st), do: lua_difftime([t2, 0 | rest], st)

  def lua_difftime([t2, t1 | _rest], st) when is_number(t2) and is_number(t1),
    do: {[(t2 - t1) * 1.0], st}

  def lua_difftime(_args, st), do: lua_error("os.difftime: expects two numbers of seconds", st)

  @doc false
  def lua_clock(_args, st) do
    since_start =
      :erlang.convert_time_unit(
        :erlang.monotonic_time() - :erlang.system_info(:start_time),
        :native,
        :microsecond
      )

    {[since_start / 1_000_000], st}
  end

  # -- os.time ----------------------------------------------------------------

  # A field as an integer: a number with no fraction, or integer text, as
  # Lua's `lua_tointegerx` reads it.
  defp field(fields, name, default) do
    case Map.get(fields, name) do
      nil when default == nil -> {:error, "field '#{name}' missing in date table"}
      nil -> {:ok, default}
      value when is_integer(value) -> {:ok, value}
      value when is_float(value) and value == trunc(value) -> {:ok, trunc(value)}
      value when is_binary(value) -> integer_text(name, value)
      _other -> {:error, "field '#{name}' is not an integer"}
    end
  end

  defp integer_text(name, text) do
    case Integer.parse(String.trim(text)) do
      {value, ""} -> {:ok, value}
      _other -> {:error, "field '#{name}' is not an integer"}
    end
  end

  # Lua normalises out-of-range fields (month 13 is January of the next
  # year, day 0 the last day of the month before), so the month folds
  # into the year and the rest is added as days and seconds.
  defp unix(year, month, day, seconds_of_day) do
    year = year + Integer.floor_div(month - 1, 12)
    month = Integer.mod(month - 1, 12) + 1

    if year in 0..9999 do
      days = :calendar.date_to_gregorian_days(year, month, 1) - @epoch_days + day - 1
      {:ok, days * 86_400 + seconds_of_day}
    else
      {:error, "the year must be within 0..9999"}
    end
  end

  # -- os.date ----------------------------------------------------------------

  defp seconds([]), do: {:ok, System.system_time(:second)}
  defp seconds([nil | _rest]), do: seconds([])
  defp seconds([t | _rest]) when is_integer(t), do: {:ok, t}
  defp seconds([t | _rest]) when is_float(t), do: {:ok, floor(t)}
  defp seconds(_other), do: {:error, "the time must be a number of Unix seconds"}

  defp datetime(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, datetime} -> {:ok, datetime}
      {:error, _reason} -> {:error, "#{seconds} is out of range for a date"}
    end
  end

  defp fields(datetime) do
    date = DateTime.to_date(datetime)

    [
      {"year", datetime.year},
      {"month", datetime.month},
      {"day", datetime.day},
      {"hour", datetime.hour},
      {"min", datetime.minute},
      {"sec", datetime.second},
      {"wday", rem(Date.day_of_week(date), 7) + 1},
      {"yday", Date.day_of_year(date)},
      {"isdst", false}
    ]
  end

  @doc false
  # Public for the tests: `format` as C's strftime writes it for a UTC
  # `datetime` in the C locale.
  @spec strftime(String.t(), DateTime.t()) :: {:ok, String.t()} | {:error, String.t()}
  def strftime(format, datetime) do
    case conversions(format, datetime, []) do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      {:error, _message} = error -> error
    end
  end

  defp conversions(<<>>, _datetime, acc), do: {:ok, Enum.reverse(acc)}

  defp conversions(<<"%", modifier, c, rest::binary>>, datetime, acc)
       when (modifier == ?E and c in @e_modified) or (modifier == ?O and c in @o_modified),
       do: conversions(<<"%", c, rest::binary>>, datetime, acc)

  defp conversions(<<"%", c::utf8, rest::binary>>, datetime, acc) do
    case conversion(c, datetime) do
      {:format, format} ->
        {:ok, text} = conversions(format, datetime, [])
        conversions(rest, datetime, [text | acc])

      :error ->
        modified = if c in [?E, ?O], do: String.slice(rest, 0, 1), else: ""
        {:error, "invalid conversion specifier '%#{<<c::utf8>>}#{modified}'"}

      text ->
        conversions(rest, datetime, [text | acc])
    end
  end

  defp conversions(<<"%">>, _datetime, _acc),
    do: {:error, "invalid conversion specifier '%'"}

  # A % before a byte that is not UTF-8: no conversion, so refused too.
  defp conversions(<<"%", byte, _rest::binary>>, _datetime, _acc),
    do: {:error, "invalid conversion specifier '%' followed by byte #{byte}"}

  defp conversions(<<byte, rest::binary>>, datetime, acc),
    do: conversions(rest, datetime, [byte | acc])

  defp conversion(?a, dt), do: dt |> day_name() |> String.slice(0, 3)
  defp conversion(?A, dt), do: day_name(dt)
  defp conversion(?b, dt), do: dt |> month_name() |> String.slice(0, 3)
  defp conversion(?h, dt), do: conversion(?b, dt)
  defp conversion(?B, dt), do: month_name(dt)
  defp conversion(?c, _dt), do: {:format, "%a %b %e %H:%M:%S %Y"}
  defp conversion(?C, dt), do: pad(div(dt.year, 100), 2)
  defp conversion(?d, dt), do: pad(dt.day, 2)
  defp conversion(?D, _dt), do: {:format, "%m/%d/%y"}
  defp conversion(?e, dt), do: String.pad_leading(Integer.to_string(dt.day), 2)
  defp conversion(?F, _dt), do: {:format, "%Y-%m-%d"}
  defp conversion(?g, dt), do: dt |> iso_week() |> elem(0) |> rem(100) |> pad(2)
  defp conversion(?G, dt), do: dt |> iso_week() |> elem(0) |> Integer.to_string()
  defp conversion(?H, dt), do: pad(dt.hour, 2)
  defp conversion(?I, dt), do: pad(rem(dt.hour + 11, 12) + 1, 2)
  defp conversion(?j, dt), do: pad(Date.day_of_year(dt), 3)
  defp conversion(?m, dt), do: pad(dt.month, 2)
  defp conversion(?M, dt), do: pad(dt.minute, 2)
  defp conversion(?n, _dt), do: "\n"
  defp conversion(?p, dt), do: if(dt.hour < 12, do: "AM", else: "PM")
  defp conversion(?r, _dt), do: {:format, "%I:%M:%S %p"}
  defp conversion(?R, _dt), do: {:format, "%H:%M"}
  defp conversion(?S, dt), do: pad(dt.second, 2)
  defp conversion(?t, _dt), do: "\t"
  defp conversion(?T, _dt), do: {:format, "%H:%M:%S"}
  defp conversion(?u, dt), do: Integer.to_string(Date.day_of_week(dt))
  # Weeks starting on Sunday (%U) or Monday (%W); days before the first
  # such day are week 0.
  defp conversion(?U, dt), do: pad(div(Date.day_of_year(dt) + 6 - sunday_based(dt), 7), 2)

  defp conversion(?W, dt),
    do: pad(div(Date.day_of_year(dt) + 6 - (Date.day_of_week(dt) - 1), 7), 2)

  defp conversion(?V, dt), do: dt |> iso_week() |> elem(1) |> pad(2)
  defp conversion(?w, dt), do: Integer.to_string(sunday_based(dt))
  defp conversion(?x, _dt), do: {:format, "%m/%d/%y"}
  defp conversion(?X, _dt), do: {:format, "%H:%M:%S"}
  defp conversion(?y, dt), do: pad(rem(dt.year, 100), 2)
  defp conversion(?Y, dt), do: Integer.to_string(dt.year)
  defp conversion(?z, _dt), do: "+0000"
  defp conversion(?Z, _dt), do: "UTC"
  defp conversion(?%, _dt), do: "%"
  defp conversion(_c, _dt), do: :error

  defp day_name(dt), do: Enum.at(@day_names, Date.day_of_week(dt) - 1)
  defp month_name(dt), do: Enum.at(@month_names, dt.month - 1)

  # 0 for Sunday .. 6 for Saturday.
  defp sunday_based(dt), do: rem(Date.day_of_week(dt), 7)

  defp iso_week(dt), do: :calendar.iso_week_number({dt.year, dt.month, dt.day})

  defp pad(n, width), do: n |> Integer.to_string() |> String.pad_leading(width, "0")

  defp lua_error(message, st), do: :luerl_lib.lua_error({:error_message, message}, st)
end
