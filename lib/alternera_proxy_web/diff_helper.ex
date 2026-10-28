defmodule AlterneraProxyWeb.DiffHelper do
  @moduledoc """
  Computes line-by-line diffs between two strings for display in templates.
  """

  require Logger

  @doc """
  Computes a unified diff between expected and actual strings.
  Returns a list of `{type, line}` tuples where type is :equal, :removed, :added, or :separator.

  Both values are normalized to pretty-printed JSON if possible.
  Only context lines around changes are included (3 lines of context).
  """
  def compute_diff(expected, actual) when is_binary(expected) and is_binary(actual) do
    expected_lines = normalize_for_diff(expected) |> String.split("\n")
    actual_lines = normalize_for_diff(actual) |> String.split("\n")

    diff_lines = List.myers_difference(expected_lines, actual_lines)

    all_lines =
      Enum.flat_map(diff_lines, fn
        {:eq, lines} -> Enum.map(lines, &{:equal, &1})
        {:del, lines} -> Enum.map(lines, &{:removed, &1})
        {:ins, lines} -> Enum.map(lines, &{:added, &1})
      end)

    filter_with_context(all_lines, 3)
  end

  def compute_diff(expected, actual) do
    expected_str = if is_binary(expected), do: expected, else: inspect(expected)
    actual_str = if is_binary(actual), do: actual, else: inspect(actual)
    compute_diff(expected_str, actual_str)
  end

  defp normalize_for_diff(str) do
    case Jason.decode(str) do
      {:ok, decoded} ->
        case Jason.encode(decoded, pretty: true) do
          {:ok, pretty} ->
            pretty

          {:error, reason} ->
            Logger.debug("[DiffHelper] Failed to pretty-print JSON: #{inspect(reason)}")
            str
        end

      {:error, _} ->
        str
    end
  end

  defp filter_with_context(lines, context_size) do
    indexed = Enum.with_index(lines)

    change_indices =
      indexed
      |> Enum.filter(fn {{type, _}, _idx} -> type != :equal end)
      |> Enum.map(fn {_, idx} -> idx end)
      |> MapSet.new()

    if MapSet.size(change_indices) == 0 do
      []
    else
      include_indices =
        change_indices
        |> Enum.flat_map(fn idx ->
          max(0, idx - context_size)..min(length(lines) - 1, idx + context_size)
        end)
        |> MapSet.new()

      filtered =
        indexed
        |> Enum.filter(fn {_, idx} -> MapSet.member?(include_indices, idx) end)

      {result, _} =
        Enum.reduce(filtered, {[], nil}, fn {{type, line}, idx}, {acc, prev_idx} ->
          if prev_idx != nil && idx > prev_idx + 1 do
            {[{type, line}, {:separator, "···"} | acc], idx}
          else
            {[{type, line} | acc], idx}
          end
        end)

      Enum.reverse(result)
    end
  end

  @doc """
  A line diff for reading: like `compute_diff/2` (three lines of context,
  `:separator` between hunks, JSON pretty-printed first), but each line a
  map `%{type, old, new, segments}`: `old` and `new` its line numbers on
  each side (nil where it has none), and `segments` its text as
  `[{:eq | :changed, text}]`. A removed line and the added line it became
  (paired in order within a change) mark the words that differ as
  `:changed`; any other line is one `:eq` segment.
  """
  @spec numbered_diff(String.t(), String.t()) :: [map()]
  def numbered_diff(from, to) when is_binary(from) and is_binary(to) do
    from_lines = from |> normalize_for_diff() |> String.split("\n")
    to_lines = to |> normalize_for_diff() |> String.split("\n")

    {lines, _old, _new} =
      from_lines
      |> List.myers_difference(to_lines)
      |> runs()
      |> Enum.reduce({[], 1, 1}, fn run, {acc, old, new} -> number_run(run, acc, old, new) end)

    lines |> Enum.reverse() |> with_context(3)
  end

  # Myers' edits as runs: unchanged lines, or a change (lines removed and
  # lines added in their place).
  defp runs(edits) do
    {runs, change} =
      Enum.reduce(edits, {[], nil}, fn
        {:eq, lines}, {runs, nil} ->
          {[{:eq, lines} | runs], nil}

        {:eq, lines}, {runs, change} ->
          {[{:eq, lines}, change | runs], nil}

        {op, lines}, {runs, change} ->
          {runs, put_change(change || %{del: [], ins: []}, op, lines)}
      end)

    Enum.reverse(if change, do: [change | runs], else: runs)
  end

  defp put_change(change, :del, lines), do: %{change | del: change.del ++ lines}
  defp put_change(change, :ins, lines), do: %{change | ins: change.ins ++ lines}

  defp number_run({:eq, lines}, acc, old, new) do
    {acc, old, new} =
      Enum.reduce(lines, {acc, old, new}, fn line, {acc, old, new} ->
        {[%{type: :equal, old: old, new: new, segments: [{:eq, line}]} | acc], old + 1, new + 1}
      end)

    {acc, old, new}
  end

  defp number_run(%{del: del, ins: ins}, acc, old, new) do
    pairs = min(length(del), length(ins))

    {removed, old} =
      del
      |> Enum.with_index()
      |> Enum.map_reduce(old, fn {line, i}, old ->
        segments = if i < pairs, do: word_diff(line, Enum.at(ins, i), :del), else: [{:eq, line}]
        {%{type: :removed, old: old, new: nil, segments: segments}, old + 1}
      end)

    {added, new} =
      ins
      |> Enum.with_index()
      |> Enum.map_reduce(new, fn {line, i}, new ->
        segments = if i < pairs, do: word_diff(Enum.at(del, i), line, :ins), else: [{:eq, line}]
        {%{type: :added, old: nil, new: new, segments: segments}, new + 1}
      end)

    {Enum.reverse(removed ++ added) ++ acc, old, new}
  end

  # The words of `from` and `to` that differ, as one side's segments.
  defp word_diff(from, to, side) do
    from
    |> tokens()
    |> List.myers_difference(tokens(to))
    |> Enum.flat_map(fn
      {:eq, words} -> [{:eq, Enum.join(words)}]
      {^side, words} -> [{:changed, Enum.join(words)}]
      {_other, _words} -> []
    end)
  end

  defp tokens(line),
    do: Regex.split(~r/(\w+|\s+|[^\w\s])/u, line, include_captures: true, trim: true)

  defp with_context(lines, context) do
    changed =
      lines
      |> Enum.with_index()
      |> Enum.reject(fn {line, _i} -> line.type == :equal end)
      |> Enum.map(&elem(&1, 1))

    if changed == [] do
      []
    else
      keep =
        changed
        |> Enum.flat_map(&Range.new(max(0, &1 - context), min(length(lines) - 1, &1 + context)))
        |> MapSet.new()

      {kept, _previous} =
        lines
        |> Enum.with_index()
        |> Enum.filter(fn {_line, i} -> MapSet.member?(keep, i) end)
        |> Enum.flat_map_reduce(nil, fn {line, i}, previous ->
          if previous != nil and i > previous + 1,
            do: {[%{type: :separator, old: nil, new: nil, segments: [{:eq, "⋯"}]}, line], i},
            else: {[line], i}
        end)

      kept
    end
  end
end
