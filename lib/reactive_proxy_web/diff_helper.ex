defmodule ReactiveProxyWeb.DiffHelper do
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
end
