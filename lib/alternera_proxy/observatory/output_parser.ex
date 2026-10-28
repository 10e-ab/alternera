defmodule AlterneraProxy.Observatory.OutputParser do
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
  - `:test_results` - list of individual test results with error details

  Returns `{:error, :parse_failed}` if no summary line is found.
  """
  @spec parse_system_test_output(String.t()) ::
          {:ok,
           %{
             total: integer(),
             passed: integer(),
             failed: integer(),
             skipped: integer(),
             file_results: [%{file: String.t(), status: :pass | :fail}],
             test_results: [
               %{
                 test_name: String.t(),
                 test_file: String.t(),
                 status: :pass | :fail | :error,
                 error_message: String.t() | nil,
                 stacktrace: String.t() | nil
               }
             ]
           }}
          | {:error, :parse_failed}
  def parse_system_test_output(nil), do: {:error, :parse_failed}
  def parse_system_test_output(""), do: {:error, :parse_failed}

  def parse_system_test_output(raw_output) when is_binary(raw_output) do
    file_results = parse_file_results(raw_output)
    summary = parse_summary(raw_output)
    test_results = parse_test_failures(raw_output)

    case summary do
      {:ok, counts} ->
        {:ok,
         counts
         |> Map.put(:file_results, file_results)
         |> Map.put(:test_results, test_results)}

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

  @doc """
  Parses individual test failure blocks from ExUnit output.

  ExUnit failure blocks follow this pattern:

      N) test <test name> (<Module>)
         <file>:<line>
         <assertion/error message>
         code:  <code>
         left:  <left>
         right: <right>
         stacktrace:
           <file>:<line>: (test)

  Returns a list of `%{test_name, test_file, status, error_message, stacktrace}` maps.
  """
  @spec parse_test_failures(String.t()) :: [
          %{
            test_name: String.t(),
            test_file: String.t(),
            status: :fail | :error,
            error_message: String.t() | nil,
            stacktrace: String.t() | nil
          }
        ]
  def parse_test_failures(raw_output) when is_binary(raw_output) do
    # Split into per-file sections using "Running: <file>" markers
    sections = split_into_file_sections(raw_output)

    Enum.flat_map(sections, fn {_file, section_text} ->
      extract_failure_blocks(section_text)
    end)
  end

  def parse_test_failures(_), do: []

  defp split_into_file_sections(output) do
    # Split on "Running: system_test/<file>.exs" markers
    # Each section includes everything from "Running: <file>" to the next "Running:" or end
    regex = ~r/Running: (system_test\/[^\s]+\.exs)/

    case Regex.scan(regex, output, return: :index) do
      [] ->
        # No file markers — treat entire output as one section
        [{nil, output}]

      index_matches ->
        output_size = byte_size(output)

        # Extract file names directly from byte offsets (single scan pass)
        entries =
          Enum.map(index_matches, fn [{start, len}, {cap_start, cap_len}] ->
            file_name = :binary.part(output, cap_start, cap_len)
            {start, start + len, file_name}
          end)

        entries
        |> Enum.chunk_every(2, 1, [:sentinel])
        |> Enum.map(fn
          [{_match_start, content_start, file_name}, {next_start, _, _}] ->
            section_text = :binary.part(output, content_start, next_start - content_start)
            {file_name, section_text}

          [{_match_start, content_start, file_name}, :sentinel] ->
            section_text = :binary.part(output, content_start, output_size - content_start)
            {file_name, section_text}
        end)
    end
  end

  # Regex to match the start of a failure block:
  # "  N) test <test name> (<Module>)"
  @failure_header_regex ~r/^\s+\d+\) test (.+?) \(([A-Z]\S+)\)\s*$/m

  defp extract_failure_blocks(section_text) do
    case Regex.scan(@failure_header_regex, section_text, return: :index) do
      [] ->
        []

      index_matches ->
        section_size = byte_size(section_text)

        # Extract test names directly from byte offsets (single scan pass)
        entries =
          Enum.map(index_matches, fn [{start, _len}, {name_start, name_len} | _] ->
            test_name = :binary.part(section_text, name_start, name_len)
            {start, test_name}
          end)

        entries
        |> Enum.chunk_every(2, 1, [:sentinel])
        |> Enum.map(fn
          [{start, test_name}, {next_start, _}] ->
            block_text = :binary.part(section_text, start, next_start - start)
            parse_failure_block(test_name, block_text)

          [{start, test_name}, :sentinel] ->
            block_text = :binary.part(section_text, start, section_size - start)
            parse_failure_block(test_name, block_text)
        end)
    end
  end

  defp parse_failure_block(test_name, block_text) do
    lines = String.split(block_text, "\n")

    # Extract file:line from the second line
    test_file = extract_test_file(lines)

    # Extract error message (everything between file:line and stacktrace:)
    {error_message, stacktrace} = extract_error_and_stacktrace(block_text)

    # Determine status — runtime errors get :error, assertion failures get :fail
    # Match actual exception class names (e.g. "** (RuntimeError)") to avoid
    # false positives from assertion messages that happen to contain "** ("
    status =
      if Regex.match?(~r/\*\* \([A-Z][A-Za-z.]+Error\)/, block_text) do
        :error
      else
        :fail
      end

    %{
      test_name: String.trim(test_name),
      test_file: test_file || "unknown",
      status: status,
      error_message: truncate_if_needed(error_message),
      stacktrace: truncate_if_needed(stacktrace)
    }
  end

  defp extract_test_file(lines) do
    # The file:line is typically the second non-empty line, matching "     <file>:<line>"
    Enum.find_value(lines, fn line ->
      trimmed = String.trim(line)

      case Regex.run(~r/^(system_test\/\S+\.exs:\d+)/, trimmed) do
        [_, file_line] -> file_line
        nil -> nil
      end
    end)
  end

  defp extract_error_and_stacktrace(block_text) do
    # Split block at "stacktrace:" marker
    case String.split(block_text, ~r/^\s+stacktrace:\s*$/m, parts: 2) do
      [before_st, after_st] ->
        error_msg = extract_error_message(before_st)
        stacktrace = String.trim(after_st)
        stacktrace = if stacktrace == "", do: nil, else: stacktrace

        {error_msg, stacktrace}

      [_no_stacktrace] ->
        error_msg = extract_error_message(block_text)
        {error_msg, nil}
    end
  end

  defp extract_error_message(text) do
    lines = String.split(text, "\n")

    # Skip the header line "N) test ..." and the file:line line
    # The error message starts after those two lines
    error_lines =
      lines
      |> Enum.drop_while(fn line ->
        trimmed = String.trim(line)

        String.match?(trimmed, ~r/^\d+\) test/) or
          String.match?(trimmed, ~r/^system_test\/\S+\.exs:\d+/) or
          trimmed == ""
      end)
      |> Enum.map_join("\n", &String.trim_leading/1)
      |> String.trim()

    if error_lines == "", do: nil, else: error_lines
  end

  @max_field_size 10_000

  defp truncate_if_needed(nil), do: nil

  defp truncate_if_needed(text) when byte_size(text) > @max_field_size do
    # Truncate at byte boundary and fix any incomplete UTF-8 sequence at the end
    truncated = binary_part(text, 0, @max_field_size)

    case :unicode.characters_to_binary(truncated) do
      {:incomplete, valid, _rest} -> valid <> "\n... [truncated]"
      {:error, valid, _rest} -> valid <> "\n... [truncated]"
      valid when is_binary(valid) -> valid <> "\n... [truncated]"
    end
  end

  defp truncate_if_needed(text), do: text
end
