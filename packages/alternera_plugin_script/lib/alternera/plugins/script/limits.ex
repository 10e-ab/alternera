defmodule Alternera.Plugins.Script.Limits do
  @moduledoc """
  Size guards in front of the Lua library functions that build a string in
  one step.

  The call process's limits (`Script.Sandbox`) catch memory that grows: the
  VM checks the heap when it collects garbage, and the watchdog polls the
  heap and the binaries. Neither can stop one allocation that is already
  too large. `string.rep("x", 1e12)`, or `table.concat` of a table holding
  the same megabyte string ten thousand times, asks for its whole result in
  one call, and an allocation that size takes the node down, not the
  script. These wrappers work out how large the result can get from the
  arguments first and raise a Lua error above the cap; below it they call
  Luerl's own function:

    * `string.rep(s, n, sep)`: `#s * n + #sep * (n - 1)`, and at least `n`:
      Luerl builds a list for the repetitions, so an empty `s` repeated
      `1e12` times costs memory and time though its result is empty.
    * `table.concat(t, sep, i, j)`: the elements' lengths and the
      separators, counted until the cap is passed.
    * `string.format(fmt, ...)`: the format and four times each argument
      (`%q` escapes); padding widths build lists on the heap, which the
      heap limit sees.
    * `string.gsub(s, pattern, repl, n)`: with a string `repl`, every match
      replaced by `repl` with each `%d` expanded to all of `s`; with a
      function or a table, the replacements counted as they are produced.

  The cap is set per call (`put_cap/2`): a quarter of the call's memory
  limit. `json.encode` and the encoding of the script's result check
  their size against it as well (`check/2`).
  """

  @cap :max_string_bytes

  # A number written as a string is never longer than this.
  @number_bytes 32

  @doc "The library functions this module replaces, as global paths."
  @spec guarded() :: [{[String.t()], (list(), tuple() -> {list(), tuple()})}]
  def guarded do
    [
      {["string", "rep"], &__MODULE__.string_rep/2},
      {["string", "format"], &__MODULE__.string_format/2},
      {["string", "gsub"], &__MODULE__.string_gsub/2},
      {["table", "concat"], &__MODULE__.table_concat/2}
    ]
  end

  @doc "Sets the largest string a call may build."
  @spec put_cap(tuple(), pos_integer()) :: tuple()
  def put_cap(st, bytes), do: :luerl.put_private(@cap, bytes, st)

  @doc "The cap of the state, in bytes."
  @spec cap(tuple()) :: pos_integer()
  def cap(st), do: :luerl.get_private(@cap, st)

  @doc "`:ok` when `size` bytes fit under the cap, or `{:error, message}`."
  @spec check(non_neg_integer(), tuple()) :: :ok | {:error, String.t()}
  def check(size, st) do
    cap = cap(st)

    if size > cap,
      do: {:error, "the result would be #{size} bytes; a script may build at most #{cap}"},
      else: :ok
  end

  # The count and the indices are read as Luerl reads them
  # (`:luerl_lib.arg_to_integer/1`), so a count written as a string in any
  # Lua numeral form ("1e12", "1000.0", "0x400", " 7 ") is sized as the
  # number Luerl will use. One that does not convert is left to Luerl's own
  # function, which raises its bad-argument error.
  @doc false
  def string_rep([s, n | rest] = args, st) do
    count = lua_integer(n)

    if is_integer(count) and count > 0 do
      sep = List.first(rest) || ""
      guard("string.rep", max(len(s) * count + len(sep) * (count - 1), count), st)
    end

    :luerl_lib_string.rep(nil, args, st)
  end

  def string_rep(args, st), do: :luerl_lib_string.rep(nil, args, st)

  @doc false
  def string_format([fmt | values] = args, st) do
    guard("string.format", len(fmt) + 4 * Enum.reduce(values, 0, &(len(&1) + &2)), st)
    :luerl_lib_string.format(nil, args, st)
  end

  def string_format(args, st), do: :luerl_lib_string.format(nil, args, st)

  @doc false
  def string_gsub([s, pattern, repl | rest], st) when is_binary(repl) or is_number(repl) do
    subject = len(s)
    matches = min(max_count(rest), subject + 1)
    repl = to_string(repl)
    captures = repl |> :binary.matches("%") |> length()
    guard("string.gsub", subject + matches * (byte_size(repl) + captures * subject), st)
    :luerl_lib_string.gsub(nil, [s, pattern, repl | rest], st)
  end

  # A function or a table: replaced by a function that asks it and counts
  # what it hands back, under a key of this call's own (a replacement
  # function may call gsub too).
  def string_gsub([s, pattern, repl | rest], st) do
    key = {:gsub_bytes, make_ref()}
    st = :luerl.put_private(key, len(s), st)

    counting = fn captures, st ->
      {results, st} = replacement(repl, captures, st)
      total = :luerl.get_private(key, st) + len(List.first(results))
      guard("string.gsub", total, st)
      {results, :luerl.put_private(key, total, st)}
    end

    {wrapped, st} = :luerl.encode(counting, st)
    {results, st} = :luerl_lib_string.gsub(nil, [s, pattern, wrapped | rest], st)
    {results, :luerl.delete_private(key, st)}
  end

  def string_gsub(args, st), do: :luerl_lib_string.gsub(nil, args, st)

  defp replacement({:tref, _index} = table, [key | _rest], st) do
    {value, st} = :luerl_emul.get_table_key(table, key, st)
    {[value], st}
  end

  defp replacement(function, captures, st), do: :luerl_emul.functioncall(function, captures, st)

  @doc false
  def table_concat([{:tref, _index} = table | rest] = args, st) do
    sep = Enum.at(rest, 0) || ""
    first = lua_integer(Enum.at(rest, 1) || 1)
    last = Enum.at(rest, 2)
    last = if last == nil, do: nil, else: lua_integer(last)

    if is_integer(first) and last != :error,
      do: concat_size(table, len(sep), first, last, 0, st)

    :luerl_lib_table.concat(nil, args, st)
  end

  def table_concat(args, st), do: :luerl_lib_table.concat(nil, args, st)

  # Sums element lengths from `index` on, to `last` or the first nil, and
  # raises as soon as the sum passes the cap. A missing element is left to
  # `table.concat`, which says so.
  defp concat_size(_table, _sep, index, last, _size, _st) when last != nil and index > last,
    do: :ok

  defp concat_size(table, sep, index, last, size, st) do
    case :luerl_heap.raw_get_table_key(table, index, st) do
      nil ->
        :ok

      value ->
        size = size + len(value) + sep
        guard("table.concat", size, st)
        concat_size(table, sep, index + 1, last, size, st)
    end
  end

  defp guard(name, size, st) do
    case check(size, st) do
      :ok -> :ok
      {:error, message} -> :luerl_lib.lua_error({:error_message, "#{name}: #{message}"}, st)
    end
  end

  defp len(value) when is_binary(value), do: byte_size(value)
  defp len(value) when is_number(value), do: @number_bytes
  defp len(_value), do: @number_bytes

  defp lua_integer(value) do
    case :luerl_lib.arg_to_integer(value) do
      n when is_integer(n) -> n
      :error -> :error
    end
  end

  # Fewer replacements than asked for never cost more, so a count that
  # does not convert counts as no bound.
  defp max_count([n | _rest]) do
    case lua_integer(n) do
      n when is_integer(n) -> max(n, 0)
      :error -> :infinity
    end
  end

  defp max_count(_rest), do: :infinity
end
