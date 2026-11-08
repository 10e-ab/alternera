defmodule AlterneraProxy.Plugins.Script.Helpers do
  @moduledoc """
  The clock, ID and random helpers of a script's Lua state, for what `os`
  gave before the sandbox removed it (`Script.Lua`), in pipeline Script
  steps and mock response scripts alike:

      now()                   -- "2026-10-23T18:50:03Z", UTC, whole seconds
      now("ms") / now("unix") -- Unix milliseconds / seconds, integers
      time.add(t, seconds)    -- t (ISO 8601 text or a Unix number) moved by
                              -- seconds; the same kind back
      uuid()                  -- a random UUID, version 4
      random.int(min, max)    -- an integer in min..max, both included
      random.pick(list)       -- one element of a non-empty array
      random.string(n [, alphabet]) -- n characters, letters and digits
                              -- by default
      random.seed(v)          -- seeds the random helpers (uuid included)
                              -- from v, so the same v gives the same
                              -- values: random but stable per input

  The date functions of `os` (`os.date`, `os.time`, `os.difftime`,
  `os.clock`) come back too, written in `Script.LuaOs`, which
  `install/1` puts in the state alongside these: `os.date("%F", t)` turns
  Unix seconds into `YYYY-MM-DD`.

  The random helpers draw from the call process's generator, or from the
  seeded one after `random.seed`; the seed lasts one call (`put_call/1`).
  Nothing here is cryptographically meant: `uuid()` is unique, not secret.

  It also replaces `tonumber`: Luerl returns a float for every number it
  reads (`tonumber("42")` is `42.0`, which `json.encode` writes as
  `42.0`), where Lua 5.3 returns an integer for integer text. An integer
  string, decimal or hex, or any text read with a base, now comes back as
  an integer when it fits.
  """

  alias AlterneraProxy.Plugins.Script.LuaOs

  @random :script_random

  @alphanumeric ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
  @max_string 10_000

  # Defined in Lua, over the Elixir helpers: `random.pick` needs the
  # array's length, and the `tonumber` fix wraps the built-in.
  @lua """
  random.pick = function(list)
    if type(list) ~= "table" or #list == 0 then
      error("random.pick: expects a non-empty array")
    end
    return list[random.int(1, #list)]
  end

  do
    local builtin = tonumber
    tonumber = function(v, base)
      -- Luerl's tonumber fails on an explicit nil base.
      local n
      if base == nil then n = builtin(v) else n = builtin(v, base) end
      if n ~= nil and math.type(n) == "float" and type(v) == "string" then
        local text = string.match(v, "^%s*(.-)%s*$")
        if base ~= nil or string.match(text, "^[-+]?%d+$") or string.match(text, "^[-+]?0[xX]%x+$") then
          return math.tointeger(n) or n
        end
      end
      return n
    end
  end
  """

  @doc """
  Adds `now`, `time`, `uuid` and `random`, the `os` date functions
  (`Script.LuaOs`), and the `tonumber` fix, to a prepared state.
  """
  @spec install(tuple()) :: tuple()
  def install(st) do
    {now, st} = :luerl.encode(&__MODULE__.lua_now/2, st)
    {uuid, st} = :luerl.encode(&__MODULE__.lua_uuid/2, st)
    {add, st} = :luerl.encode(&__MODULE__.lua_time_add/2, st)
    {int, st} = :luerl.encode(&__MODULE__.lua_random_int/2, st)
    {string, st} = :luerl.encode(&__MODULE__.lua_random_string/2, st)
    {seed, st} = :luerl.encode(&__MODULE__.lua_random_seed/2, st)

    {time, st} = :luerl_heap.alloc_table([{"add", add}], st)

    {random, st} =
      :luerl_heap.alloc_table([{"int", int}, {"string", string}, {"seed", seed}], st)

    st =
      Enum.reduce([{"now", now}, {"uuid", uuid}, {"time", time}, {"random", random}], st, fn
        {name, value}, st ->
          {:ok, st} = :luerl.set_table_keys([name], value, st)
          st
      end)

    st = LuaOs.install(st)
    {:ok, _result, st} = :luerl.do(@lua, st)
    put_call(st)
  end

  @doc "Starts a call with no seed: the random helpers use the process's generator."
  @spec put_call(tuple()) :: tuple()
  def put_call(st), do: :luerl.put_private(@random, nil, st)

  # -- the Lua functions ----------------------------------------------------

  @doc false
  def lua_now([], st), do: lua_now([nil], st)

  def lua_now([format | _rest], st) do
    case format do
      nil ->
        {[iso(DateTime.utc_now())], st}

      "iso" ->
        {[iso(DateTime.utc_now())], st}

      "ms" ->
        {[System.system_time(:millisecond)], st}

      "unix" ->
        {[System.system_time(:second)], st}

      other ->
        lua_error(~s(now: the format is "iso", "ms" or "unix"; got #{inspect(other)}), st)
    end
  end

  @doc false
  def lua_time_add([t, seconds | _rest], st) when is_number(seconds) do
    cond do
      is_number(t) ->
        {[number(t + seconds)], st}

      is_binary(t) ->
        case DateTime.from_iso8601(t) do
          {:ok, datetime, _offset} ->
            ms = round(seconds * 1000)

            moved =
              if rem(ms, 1000) == 0,
                do: DateTime.add(datetime, div(ms, 1000), :second),
                else: DateTime.add(datetime, ms, :millisecond)

            {[DateTime.to_iso8601(moved)], st}

          {:error, reason} ->
            lua_error("time.add: #{inspect(t)} is not an ISO 8601 time (#{reason})", st)
        end

      true ->
        lua_error("time.add: the time must be ISO 8601 text or a Unix number", st)
    end
  end

  def lua_time_add(_args, st),
    do: lua_error("time.add: expects a time and a number of seconds", st)

  @doc false
  def lua_uuid(_args, st) do
    {bytes, st} = random_bytes(16, st)
    <<a::48, _::4, b::12, _::2, c::62>> = bytes
    raw = <<a::48, 4::4, b::12, 2::2, c::62>>

    <<p1::binary-size(4), p2::binary-size(2), p3::binary-size(2), p4::binary-size(2),
      p5::binary-size(6)>> = raw

    hex = &Base.encode16(&1, case: :lower)
    {[Enum.map_join([p1, p2, p3, p4, p5], "-", hex)], st}
  end

  @doc false
  def lua_random_int([min, max | _rest], st) do
    with {:ok, min} <- integer(min),
         {:ok, max} <- integer(max),
         true <- min <= max do
      {n, st} = uniform(max - min + 1, st)
      {[min + n - 1], st}
    else
      _invalid -> lua_error("random.int: expects two integers, min <= max", st)
    end
  end

  def lua_random_int(_args, st), do: lua_error("random.int: expects min and max", st)

  @doc false
  def lua_random_string([n | rest], st) do
    alphabet =
      case rest do
        [text | _] when is_binary(text) and text != "" -> String.to_charlist(text)
        [nil | _] -> @alphanumeric
        [] -> @alphanumeric
        _other -> :invalid
      end

    case {integer(n), alphabet} do
      {_n, :invalid} ->
        lua_error("random.string: the alphabet must be non-empty text", st)

      {{:ok, n}, alphabet} when n >= 0 and n <= @max_string ->
        size = length(alphabet)

        {chars, st} =
          Enum.map_reduce(List.duplicate(nil, n), st, fn nil, st ->
            {i, st} = uniform(size, st)
            {Enum.at(alphabet, i - 1), st}
          end)

        {[List.to_string(chars)], st}

      _other ->
        lua_error("random.string: the length must be an integer of 0..#{@max_string}", st)
    end
  end

  def lua_random_string(_args, st), do: lua_error("random.string: expects a length", st)

  @doc false
  def lua_random_seed([value | _rest], st) when is_binary(value) or is_number(value) do
    seed = :erlang.phash2(value, 4_294_967_296)
    {[], :luerl.put_private(@random, :rand.seed_s(:exsss, seed), st)}
  end

  def lua_random_seed(_args, st), do: lua_error("random.seed: expects text or a number", st)

  # -- internals --------------------------------------------------------------

  defp iso(datetime), do: datetime |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp number(value) when is_float(value) and value == trunc(value), do: trunc(value)
  defp number(value), do: value

  defp integer(value) when is_integer(value), do: {:ok, value}
  defp integer(value) when is_float(value) and value == trunc(value), do: {:ok, trunc(value)}
  defp integer(_value), do: :error

  # 1..n, from the seeded generator when there is one.
  defp uniform(n, st) do
    case :luerl.get_private(@random, st) do
      nil ->
        {:rand.uniform(n), st}

      state ->
        {value, state} = :rand.uniform_s(n, state)
        {value, :luerl.put_private(@random, state, st)}
    end
  end

  defp random_bytes(count, st) do
    case :luerl.get_private(@random, st) do
      nil ->
        {:crypto.strong_rand_bytes(count), st}

      _seeded ->
        {bytes, st} =
          Enum.map_reduce(1..count, st, fn _i, st ->
            {b, st} = uniform(256, st)
            {b - 1, st}
          end)

        {:erlang.list_to_binary(bytes), st}
    end
  end

  defp lua_error(message, st), do: :luerl_lib.lua_error({:error_message, message}, st)
end
