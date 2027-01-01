defmodule Alternera.JsonSchema.TimeLimit.PatternCost do
  @moduledoc """
  An upper estimate of the steps the regex engine takes for one match, read
  from the pattern's source.

  A backtracking engine tries what follows a repeat once for each length the
  repeat may have, so the lengths of repeats in a row multiply: `^.*\\s*@` on
  a text of n characters takes n * n steps, though it starts at one place. A
  limit on backtracking (`JSV`'s) does not count the characters scanned
  between two backtracks, so it does not bound that.

  Each part of a pattern is `{ways, steps}`: how many times what follows it
  may be tried, and the steps to try all of them. The estimate does not see
  that two neighbours exclude each other (`[a-z]+-[a-z]+`), so it errs on the
  high side. What it cannot read (options, recursion, conditions, back
  references, verbs, `\\Q`, a repeat without end around something that itself
  matches in several ways) is `:unknown`.
  """

  import Bitwise

  # Above any limit a caller sets, and small enough to multiply.
  @most 1 <<< 60
  # A repeat of a part that matches in several ways is followed this far.
  @most_times 64

  @type part :: {pos_integer(), non_neg_integer()}

  @doc """
  The steps of one match of `source`, tried at one place in a text of at most
  `length` characters, or `:unknown`.
  """
  @spec steps(String.t(), pos_integer()) :: pos_integer() | :unknown
  def steps(source, length) do
    case alternatives(source, length, {0, 0}, {1, 0}) do
      {{_ways, steps}, ""} -> steps
      {_part, _unopened} -> :unknown
    end
  catch
    {__MODULE__, :unknown} -> :unknown
  end

  # Up to the `)` of the group, or the end.
  defp alternatives("", _length, all, one), do: {either(all, one), ""}
  defp alternatives(<<?), _rest::binary>> = rest, _length, all, one), do: {either(all, one), rest}

  defp alternatives(<<?|, rest::binary>>, length, all, one),
    do: alternatives(rest, length, either(all, one), {1, 0})

  defp alternatives(source, length, all, one) do
    {part, rest} = atom(source, length)
    {part, rest} = repeated(part, rest, length)
    alternatives(rest, length, all, next(one, part))
  end

  defp either({ways, steps}, {more_ways, more_steps}),
    do: {most(ways + more_ways), most(steps + more_steps + 1)}

  defp next({ways, steps}, {more_ways, more_steps}),
    do: {most(ways * more_ways), most(steps + ways * more_steps)}

  # ---- One part -------------------------------------------------------------

  defp atom(<<"(?:", rest::binary>>, length), do: group(rest, length)
  defp atom(<<"(?=", rest::binary>>, length), do: rest |> group(length) |> ahead()
  defp atom(<<"(?!", rest::binary>>, length), do: rest |> group(length) |> ahead()
  defp atom(<<"(?<=", rest::binary>>, length), do: rest |> group(length) |> behind()
  defp atom(<<"(?<!", rest::binary>>, length), do: rest |> group(length) |> behind()

  defp atom(<<"(?<", rest::binary>>, length) do
    case String.split(rest, ">", parts: 2) do
      [_name, rest] -> group(rest, length)
      _unclosed -> unknown()
    end
  end

  defp atom(<<"(?", _rest::binary>>, _length), do: unknown()
  defp atom(<<"(*", _rest::binary>>, _length), do: unknown()
  defp atom(<<?(, rest::binary>>, length), do: group(rest, length)
  defp atom(<<"[^]", rest::binary>>, _length), do: class(rest)
  defp atom(<<"[]", rest::binary>>, _length), do: class(rest)
  defp atom(<<?[, rest::binary>>, _length), do: class(rest)

  # A back reference compares as much as the group it names took, `\X` scans
  # a whole cluster of marks, and `\Q` quotes what follows.
  defp atom(<<?\\, kind, _rest::binary>>, _length) when kind in ?1..?9 or kind in ~c"kgXQE",
    do: unknown()

  defp atom(<<?\\, kind, ?{, rest::binary>>, _length) when kind in ~c"pPxo" do
    case String.split(rest, "}", parts: 2) do
      [_name, rest] -> {{1, 1}, rest}
      _unclosed -> unknown()
    end
  end

  defp atom(<<?\\, _escaped::utf8, rest::binary>>, _length), do: {{1, 1}, rest}
  defp atom(<<_char::utf8, rest::binary>>, _length), do: {{1, 1}, rest}
  defp atom(_not_text, _length), do: unknown()

  defp group(source, length) do
    case alternatives(source, length, {0, 0}, {1, 0}) do
      {part, <<?), rest::binary>>} -> {part, rest}
      {_part, ""} -> unknown()
    end
  end

  # A look-around is not tried again for what follows it. One that looks
  # behind is tried from each place its lengths allow.
  defp ahead({{_ways, steps}, rest}), do: {{1, steps}, rest}
  defp behind({{ways, steps}, rest}), do: {{1, most(ways * steps)}, rest}

  defp class(<<?\\, ?Q, _rest::binary>>), do: unknown()
  defp class(<<?\\, _escaped::utf8, rest::binary>>), do: class(rest)
  defp class(<<?[, kind, _rest::binary>>) when kind in ~c":.=", do: unknown()
  defp class(<<?], rest::binary>>), do: {{1, 1}, rest}
  defp class(<<_char::utf8, rest::binary>>), do: class(rest)
  defp class(_unclosed), do: unknown()

  # ---- Its repeats ----------------------------------------------------------

  defp repeated(part, <<?*, rest::binary>>, length), do: repeat(part, 0, :infinity, rest, length)
  defp repeated(part, <<?+, rest::binary>>, length), do: repeat(part, 1, :infinity, rest, length)
  defp repeated(part, <<??, rest::binary>>, length), do: repeat(part, 0, 1, rest, length)

  # PCRE2 reads `{,3}` and blanks inside the braces as a repeat too.
  defp repeated(part, <<?{, _rest::binary>> = source, length) do
    case Regex.run(~r/\A\{[ \t]*(\d*)[ \t]*(,?)[ \t]*(\d*)[ \t]*\}/, source) do
      [_all, "", _comma, ""] -> {part, source}
      [all, least, "", ""] -> repeat(part, to_i(least), to_i(least), after_(source, all), length)
      [all, least, ",", ""] -> repeat(part, to_i(least), :infinity, after_(source, all), length)
      [all, "", ",", top] -> repeat(part, 0, to_i(top), after_(source, all), length)
      [all, least, ",", top] -> repeat(part, to_i(least), to_i(top), after_(source, all), length)
      _literal -> {part, source}
    end
  end

  defp repeated(part, rest, _length), do: {part, rest}

  defp repeat(part, least, top, rest, length) do
    {times(part, least, top, length), suffix(rest)}
  end

  # Lazy or possessive: no more steps than the plain repeat.
  defp suffix(<<sign, rest::binary>>) when sign in ~c"?+", do: rest
  defp suffix(rest), do: rest

  defp times({1, steps}, least, :infinity, length),
    do: {length + 1, most((length + least + 1) * max(steps, 1))}

  defp times({1, steps}, least, top, _length) when top >= least,
    do: {top - least + 1, most((top + 1) * max(steps, 1))}

  defp times({ways, steps}, least, top, _length)
       when is_integer(top) and top >= least and top <= @most_times do
    {all, _last, tried} =
      Enum.reduce(1..top//1, {if(least == 0, do: 1, else: 0), 1, 1}, fn time,
                                                                        {all, last, tried} ->
        now = most(last * ways)
        {if(time >= least, do: most(all + now), else: all), now, most(tried + last * steps)}
      end)

    {max(all, 1), tried}
  end

  defp times(_part, _least, _top, _length), do: unknown()

  defp after_(source, read),
    do: binary_part(source, byte_size(read), byte_size(source) - byte_size(read))

  defp to_i(digits), do: String.to_integer(digits)
  defp most(number), do: min(number, @most)
  defp unknown, do: throw({__MODULE__, :unknown})
end
