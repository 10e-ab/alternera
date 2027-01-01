defmodule Alternera.JsonSchema.TimeLimit do
  @moduledoc """
  Ends a check when its time is up, in the process it runs in, and says for
  which schemas that is soon enough.

  `JSV` has no deadline of its own. Its `:vocabularies` option lets other
  modules stand in for those that evaluate keywords, so every sub-schema that
  holds a keyword of the `validation` or `applicator` vocabulary, and every
  `$ref` (`JsonSchema.RefOnce`), reads the clock before it is evaluated
  (`check!/0`). Without `run/2` around the check that is one read of the
  process dictionary.

  One match of a pattern cannot be interrupted, and two repeats in a row, or
  one that may start anywhere, take time that grows with the square of the
  text: seconds for 64 KiB. `bounded?/1` says whether a built schema is free
  of those, from an estimate of the steps of a match
  (`TimeLimit.PatternCost`).

  A text over its schema's `maxLength` is refused without trying the
  `pattern` beside it, with or without a time limit, and the error for the
  pattern is then left out. So a short `maxLength` bounds most patterns.

  `bounded?/1` reads the validators of a built root, as they are in `JSV`
  0.28. A pattern in a shape it does not know makes the schema not bounded.
  """

  alias Alternera.JsonSchema.TimeLimit.PatternCost

  @until {__MODULE__, :until}

  # The longest text of a message that is checked where nothing can stop it
  # (`use Alternera.Plugin`'s `inline:`).
  @longest_text 64 * 1_024

  # The estimated steps one match may take: some tens of milliseconds.
  @most_steps 8_000_000

  # The same for the names of one `patternProperties`, all tried on each of
  # an object's members (9,000 in 64 KiB) with no clock read between. A try
  # costs as much as some 25 steps before its first.
  @most_name_steps 400
  @steps_to_start 25

  @doc "The `:vocabularies` option of `JSV.build/2` that reads the clock."
  @spec vocabularies() :: %{String.t() => module()}
  def vocabularies do
    %{
      "https://json-schema.org/draft/2020-12/vocab/validation" => __MODULE__.Validation,
      "https://json-schema.org/draft/2020-12/vocab/applicator" => __MODULE__.Applicator,
      "https://json-schema.org/draft-07/--fallback--vocab/validation" => __MODULE__.Validation,
      "https://json-schema.org/draft-07/--fallback--vocab/applicator" =>
        __MODULE__.Draft7Applicator
    }
  end

  @doc """
  Runs `fun` and gives `{:ok, result}`, or `:timeout` when a check in it was
  still running `time_left_ms` from now. Inside another `run/2` the sooner of
  the two times counts, and the outer one answers for its own.
  """
  @spec run(non_neg_integer() | :infinity, (-> result)) :: {:ok, result} | :timeout
        when result: term()
  def run(:infinity, fun), do: {:ok, fun.()}

  def run(time_left_ms, fun) do
    around = Process.get(@until)
    until = now() + time_left_ms

    if around && around <= until do
      {:ok, fun.()}
    else
      Process.put(@until, until)

      try do
        {:ok, fun.()}
      catch
        :throw, {__MODULE__, :time_up, ^until} -> :timeout
      after
        if around, do: Process.put(@until, around), else: Process.delete(@until)
      end
    end
  end

  @doc "Ends the `run/2` around it when its time is up."
  @spec check!() :: :ok
  def check! do
    case Process.get(@until) do
      nil -> :ok
      until -> if now() > until, do: throw({__MODULE__, :time_up, until}), else: :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ---- Which schemas ------------------------------------------------------------

  @doc """
  Whether a check against this built schema ends soon after its time is up:
  no match of a `pattern` takes more than some tens of milliseconds on a text
  of 64 KiB, or of the `maxLength` beside it, and no object's names take
  longer than that against a `patternProperties`.
  """
  @spec bounded?(JSV.Root.t()) :: boolean()
  def bounded?(%JSV.Root{validators: validators}), do: bounded_term?(validators)

  # The keywords of one sub-schema, as `TimeLimit.Validation` keeps them.
  defp bounded_term?({__MODULE__.Validation, %{keywords: keywords, without_pattern: short}}) do
    longest =
      case short do
        {max, _keywords} -> max |> max(1) |> min(@longest_text)
        nil -> @longest_text
      end

    case keywords[:pattern] do
      nil -> true
      {source, _regex} -> steps(source, longest) <= @most_steps
    end
  end

  # The names of a `patternProperties`, with their sub-schemas.
  defp bounded_term?({:jsv@props, {_named, %{} = patterns, _others}} = {_keyword, all}) do
    steps =
      for {{source, %Regex{}}, _schema} <- patterns,
          reduce: 0,
          do: (sum -> add(sum, steps(source, @longest_text)))

    steps <= @most_name_steps and
      all |> put_elem(1, Map.values(patterns)) |> bounded_term?()
  end

  defp bounded_term?(%Regex{}), do: false

  defp bounded_term?(%{__struct__: _} = struct),
    do: struct |> Map.from_struct() |> bounded_term?()

  defp bounded_term?(map) when is_map(map),
    do: Enum.all?(map, fn {key, value} -> bounded_term?(key) and bounded_term?(value) end)

  defp bounded_term?([head | tail]), do: bounded_term?(head) and bounded_term?(tail)
  defp bounded_term?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> bounded_term?()
  defp bounded_term?(_other), do: true

  @doc """
  Whether a pattern can only match at the start of a text: each of its
  top-level alternatives starts with `^`. Reads the source and says false for
  anything it does not know, such as an option set inside the pattern (`(?m)`
  would let `^` match at every line).
  """
  @spec anchored?(String.t()) :: boolean()
  def anchored?(source), do: alternative?(source)

  defp add(sum, steps) when is_integer(sum) and is_integer(steps),
    do: sum + @steps_to_start + steps

  defp add(_sum, _steps), do: :unknown

  # The steps of a match wherever it may start; one that cannot be told is
  # over every limit (an atom is more than any number).
  defp steps(source, longest) do
    case PatternCost.steps(source, longest) do
      :unknown -> :unknown
      steps -> if anchored?(source), do: steps, else: steps * longest
    end
  end

  # `^`, and not one a quantifier makes optional.
  defp alternative?(<<?^, next, _rest::binary>>) when next in ~c"*?+{", do: false
  defp alternative?(<<?^, rest::binary>>), do: outside?(rest, 0)
  defp alternative?(_other), do: false

  # Outside a character class, `depth` groups deep.
  defp outside?(<<>>, depth), do: depth == 0
  # `\Q` quotes what follows.
  defp outside?(<<?\\, ?Q, _rest::binary>>, _depth), do: false
  defp outside?(<<?\\, _escaped::utf8, rest::binary>>, depth), do: outside?(rest, depth)
  defp outside?(<<"[^]", rest::binary>>, depth), do: class?(rest, depth)
  defp outside?(<<"[]", rest::binary>>, depth), do: class?(rest, depth)
  defp outside?(<<?[, rest::binary>>, depth), do: class?(rest, depth)
  # A group: plain, `(?:`, a look-around or a named one. Not options, a
  # comment, a verb (`(*`) or a branch reset.
  defp outside?(<<"(?", kind, rest::binary>>, depth) when kind in ~c":=!<",
    do: outside?(rest, depth + 1)

  defp outside?(<<"(?", _rest::binary>>, _depth), do: false
  defp outside?(<<"(*", _rest::binary>>, _depth), do: false
  defp outside?(<<?(, rest::binary>>, depth), do: outside?(rest, depth + 1)
  defp outside?(<<?), rest::binary>>, depth) when depth > 0, do: outside?(rest, depth - 1)
  defp outside?(<<?), _rest::binary>>, _depth), do: false
  defp outside?(<<?|, rest::binary>>, 0), do: alternative?(rest)
  defp outside?(<<_char::utf8, rest::binary>>, depth), do: outside?(rest, depth)

  # Inside a character class, where a group's or an alternative's sign is a
  # character.
  defp class?(<<?\\, ?Q, _rest::binary>>, _depth), do: false
  defp class?(<<?\\, _escaped::utf8, rest::binary>>, depth), do: class?(rest, depth)
  # `[:alpha:]` and its like end with a `]` of their own.
  defp class?(<<?[, kind, _rest::binary>>, _depth) when kind in ~c":.=", do: false
  defp class?(<<?], rest::binary>>, depth), do: outside?(rest, depth)
  defp class?(<<_char::utf8, rest::binary>>, depth), do: class?(rest, depth)
  defp class?(<<>>, _depth), do: false
end
