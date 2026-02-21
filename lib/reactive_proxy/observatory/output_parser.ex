defmodule ReactiveProxy.Observatory.OutputParser do
  @moduledoc """
  Parses system test shell script output into structured results.
  """

  @doc """
  Parses the raw output from run_system_test.sh into structured results.

  Returns `{:ok, results}` with a map containing:
  - `:total` - total test count
  - `:passed` - passed test count
  - `:failed` - failed test count
  - `:skipped` - skipped test count
  - `:file_results` - list of `%{file: string, status: :pass | :fail}`

  Returns `{:error, :parse_failed}` if no summary line is found.
  """
  @spec parse_system_test_output(String.t()) ::
          {:ok,
           %{
             total: integer(),
             passed: integer(),
             failed: integer(),
             skipped: integer(),
             file_results: [%{file: String.t(), status: :pass | :fail}]
           }}
          | {:error, :parse_failed}
  def parse_system_test_output(nil), do: {:error, :parse_failed}
  def parse_system_test_output(""), do: {:error, :parse_failed}

  def parse_system_test_output(raw_output) when is_binary(raw_output) do
    file_results = parse_file_results(raw_output)
    summary = parse_summary(raw_output)

    case summary do
      {:ok, counts} ->
        {:ok, Map.put(counts, :file_results, file_results)}

      :error ->
        {:error, :parse_failed}
    end
  end

  defp parse_file_results(output) do
    # Match lines like "✓ PASSED: system_test/some_test.exs" and "✗ FAILED: system_test/some_test.exs"
    passed_regex = ~r/✓ PASSED: (.+)/
    failed_regex = ~r/✗ FAILED: (.+)/

    passed =
      Regex.scan(passed_regex, output)
      |> Enum.map(fn [_, file] -> %{file: String.trim(file), status: :pass} end)

    failed =
      Regex.scan(failed_regex, output)
      |> Enum.map(fn [_, file] -> %{file: String.trim(file), status: :fail} end)

    passed ++ failed
  end

  defp parse_summary(output) do
    # Look for the summary section with individual test counts
    # Format: "  Passed:  X" / "  Failed:  Y" / "  Skipped: Z" / "  Total:   W"
    total_regex = ~r/Individual Tests:.*?Total:\s+(\d+)/s
    passed_regex = ~r/Individual Tests:.*?Passed:\s+(\d+)/s
    failed_regex = ~r/Individual Tests:.*?Failed:\s+(\d+)/s
    skipped_regex = ~r/Individual Tests:.*?Skipped:\s+(\d+)/s

    with [_, total_str] <- Regex.run(total_regex, output),
         {total, _} <- Integer.parse(total_str) do
      passed = extract_count(passed_regex, output, 0)
      failed = extract_count(failed_regex, output, 0)
      skipped = extract_count(skipped_regex, output, 0)

      {:ok, %{total: total, passed: passed, failed: failed, skipped: skipped}}
    else
      _ ->
        # Fallback: try ExUnit-style summary "X tests, Y failures"
        parse_exunit_summary(output)
    end
  end

  defp parse_exunit_summary(output) do
    regex = ~r/(\d+) tests?, (\d+) failures?/

    case Regex.scan(regex, output) do
      [] ->
        :error

      matches ->
        # Sum up all ExUnit summaries (one per file)
        {total, failed} =
          Enum.reduce(matches, {0, 0}, fn [_, tests, failures], {t_acc, f_acc} ->
            {t, _} = Integer.parse(tests)
            {f, _} = Integer.parse(failures)
            {t_acc + t, f_acc + f}
          end)

        skipped = extract_skipped_from_exunit(output)
        passed = total - failed - skipped

        {:ok, %{total: total, passed: max(passed, 0), failed: failed, skipped: skipped}}
    end
  end

  defp extract_skipped_from_exunit(output) do
    regex = ~r/(\d+) skipped/

    Regex.scan(regex, output)
    |> Enum.reduce(0, fn [_, count_str], acc ->
      {count, _} = Integer.parse(count_str)
      acc + count
    end)
  end

  defp extract_count(regex, output, default) do
    case Regex.run(regex, output) do
      [_, count_str] ->
        {count, _} = Integer.parse(count_str)
        count

      _ ->
        default
    end
  end
end
