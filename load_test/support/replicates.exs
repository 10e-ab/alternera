# Folds N runs of one scenario into a result with a mean and a spread.
#
# One run of a scenario is not a measurement. The same scenario against the
# same build has moved by more than half between successive runs on a
# developer machine, so a single before/after comparison reads noise as
# signal. A replicate set reports the mean, and beside it the standard
# deviation, so a difference can be judged against the spread it sits in.
#
# The aggregate keeps the shape of a single result map: everything that reads
# one (the result table, the pass-rate gate, the JSON report the Observatory
# parses) sees the mean without knowing replicates exist.

defmodule LoadTest.Replicates do
  # Headline fields that get a spread row in the report.
  @spread_fields [
    {:requests_per_sec, "Successful req/s", ""},
    {:avg_response, "Avg response", "ms"},
    {:median_response, "Median response", "ms"},
    {:p95_response, "95th percentile", "ms"},
    {:max_response, "Max response", "ms"}
  ]

  @take_min [:min_response, :ttfb_min]
  @take_max [:max_response, :ttfb_max]
  @take_sum [:error_count]

  @doc """
  Aggregate a list of result maps. One result is returned untouched, so a run
  without `--replicates` is byte-for-byte what it was before.
  """
  def aggregate([single]), do: single

  def aggregate([first | _] = results) do
    first
    |> Map.new(fn {key, _value} -> {key, fold(key, Enum.map(results, &Map.get(&1, key)))} end)
    |> Map.put(:replicates, results)
    |> Map.put(:spread, spread(results))
  end

  defp fold(:error_breakdown, breakdowns), do: merge_breakdowns(breakdowns)

  defp fold(key, values) do
    numbers = Enum.filter(values, &is_number/1)

    cond do
      numbers == [] or length(numbers) != length(values) -> List.first(values)
      key in @take_min -> Enum.min(numbers)
      key in @take_max -> Enum.max(numbers)
      key in @take_sum -> Enum.sum(numbers)
      Enum.all?(numbers, &is_integer/1) -> round(mean(numbers))
      true -> Float.round(mean(numbers), 3)
    end
  end

  defp merge_breakdowns(breakdowns) do
    breakdowns
    |> Enum.reject(&is_nil/1)
    |> List.flatten()
    |> Enum.group_by(&{&1.type, &1.message})
    |> Enum.map(fn {_key, [entry | _] = entries} ->
      %{entry | count: entries |> Enum.map(& &1.count) |> Enum.sum()}
    end)
    |> Enum.sort_by(& &1.count, :desc)
  end

  @doc "Mean, sample standard deviation, extremes and coefficient of variation per headline field."
  def spread(results) do
    Map.new(@spread_fields, fn {key, _label, _unit} ->
      {key, describe(results |> Enum.map(&Map.get(&1, key)) |> Enum.filter(&is_number/1))}
    end)
  end

  @doc false
  def describe([]), do: %{n: 0, mean: 0.0, stddev: 0.0, min: 0, max: 0, cv_pct: 0.0}

  def describe(values) do
    mean = mean(values)
    stddev = stddev(values, mean)

    %{
      n: length(values),
      mean: Float.round(mean / 1, 2),
      stddev: Float.round(stddev, 2),
      min: Enum.min(values),
      max: Enum.max(values),
      cv_pct: if(mean == 0, do: 0.0, else: Float.round(stddev / mean * 100, 1))
    }
  end

  defp mean(values), do: Enum.sum(values) / length(values)

  # Sample (n - 1) deviation: the replicates are a sample of the runs this
  # build could produce, not the whole population of them.
  defp stddev([_single], _mean), do: 0.0

  defp stddev(values, mean) do
    sum_sq = values |> Enum.map(&((&1 - mean) * (&1 - mean))) |> Enum.sum()
    :math.sqrt(sum_sq / (length(values) - 1))
  end

  @doc """
  Proxy overhead computed per replicate and then described. Direct and proxy
  runs alternate inside a replicate, so pairing them cancels whatever drifted
  between replicates (thermal state, a background job) instead of folding it
  into the difference.

  `higher_is_better?` flips the sign for throughput, so a positive figure is
  always a cost.
  """
  def paired_overhead(direct, proxy, key, higher_is_better? \\ false) do
    pairs =
      Enum.zip(replicates_of(direct), replicates_of(proxy))
      |> Enum.map(fn {d, p} -> {Map.get(d, key), Map.get(p, key)} end)
      |> Enum.filter(fn {d, p} -> is_number(d) and is_number(p) and d > 0 end)

    pairs
    |> Enum.map(fn {d, p} ->
      if higher_is_better?, do: (d - p) / d * 100, else: (p - d) / d * 100
    end)
    |> describe()
  end

  defp replicates_of(nil), do: []
  defp replicates_of(%{replicates: replicates}), do: replicates
  defp replicates_of(single), do: [single]

  @doc "Print the spread table for one scenario. A no-op for a single run."
  def print_spread(direct, proxy) do
    if is_map(proxy) and Map.has_key?(proxy, :spread) do
      n = length(proxy.replicates)
      IO.puts("   Spread across #{n} replicates (mean ± stddev, CV = stddev / mean)")

      Enum.each(@spread_fields, fn {key, label, unit} ->
        IO.puts(
          "     #{String.pad_trailing(label, 18)} direct #{cell(direct, key, unit)}   proxy #{cell(proxy, key, unit)}"
        )
      end)

      median = paired_overhead(direct, proxy, :median_response)
      rps = paired_overhead(direct, proxy, :requests_per_sec, true)

      IO.puts(
        "     Paired overhead    median #{signed(median.mean)}% ± #{median.stddev}, " <>
          "throughput #{signed(rps.mean)}% ± #{rps.stddev}"
      )

      noisiest =
        [direct, proxy]
        |> Enum.filter(&(is_map(&1) and Map.has_key?(&1, :spread)))
        |> Enum.map(& &1.spread.requests_per_sec.cv_pct)
        |> Enum.max(fn -> 0.0 end)

      if noisiest > 15.0 do
        IO.puts(
          "     ⚠️  throughput CV #{noisiest}% — differences smaller than that are inside the noise; " <>
            "quiet the machine or add replicates"
        )
      end
    end
  end

  defp cell(result, key, unit) when is_map(result) do
    case result do
      %{spread: %{^key => s}} ->
        String.pad_trailing("#{num(s.mean)}#{unit} ± #{num(s.stddev)} (CV #{s.cv_pct}%)", 34)

      _ ->
        String.pad_trailing("-", 34)
    end
  end

  defp cell(_result, _key, _unit), do: String.pad_trailing("-", 34)

  # Interpolating a float prints 1000.0 as "1.0e3".
  defp num(value) when is_float(value), do: :erlang.float_to_binary(value, decimals: 1)
  defp num(value), do: to_string(value)

  defp signed(value) when value >= 0, do: "+#{value}"
  defp signed(value), do: "#{value}"
end
