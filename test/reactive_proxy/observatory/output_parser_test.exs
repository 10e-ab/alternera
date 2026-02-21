defmodule ReactiveProxy.Observatory.OutputParserTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Observatory.OutputParser

  describe "parse_system_test_output/1" do
    test "parses full output with summary section" do
      output = """
      Running: system_test/basic_test.exs
      ..
      2 tests, 0 failures
      ✓ PASSED: system_test/basic_test.exs

      Running: system_test/error_test.exs
      ..F
      3 tests, 1 failure
      ✗ FAILED: system_test/error_test.exs

      =======================
      System Test Results
      =======================

      Individual Tests:
        Passed:  4
        Failed:  1
        Skipped: 0
        Total:   5

      Test Files:
        Passed:  1
        Failed:  1
        Total:   2
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 5
      assert result.passed == 4
      assert result.failed == 1
      assert result.skipped == 0
      assert length(result.file_results) == 2

      assert %{file: "system_test/basic_test.exs", status: :pass} in result.file_results
      assert %{file: "system_test/error_test.exs", status: :fail} in result.file_results
    end

    test "parses output with skipped tests" do
      output = """
      Running: system_test/feature_test.exs
      ...
      5 tests, 0 failures, 2 skipped
      ✓ PASSED: system_test/feature_test.exs

      =======================
      System Test Results
      =======================

      Individual Tests:
        Passed:  3
        Failed:  0
        Skipped: 2
        Total:   5

      Test Files:
        Passed:  1
        Failed:  0
        Total:   1
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 5
      assert result.passed == 3
      assert result.failed == 0
      assert result.skipped == 2
    end

    test "falls back to ExUnit summary when no summary section" do
      output = """
      Running: system_test/basic_test.exs
      ..
      10 tests, 2 failures
      ✓ PASSED: system_test/basic_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 10
      assert result.passed == 8
      assert result.failed == 2
      assert result.skipped == 0
    end

    test "sums multiple ExUnit summaries" do
      output = """
      5 tests, 1 failure
      ✓ PASSED: system_test/a_test.exs
      3 tests, 0 failures
      ✓ PASSED: system_test/b_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 8
      assert result.passed == 7
      assert result.failed == 1
    end

    test "parses ExUnit summary with skipped" do
      output = """
      10 tests, 1 failure, 3 skipped
      ✗ FAILED: system_test/some_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 10
      assert result.passed == 6
      assert result.failed == 1
      assert result.skipped == 3
    end

    test "returns error for nil input" do
      assert {:error, :parse_failed} = OutputParser.parse_system_test_output(nil)
    end

    test "returns error for empty input" do
      assert {:error, :parse_failed} = OutputParser.parse_system_test_output("")
    end

    test "returns error when no summary found" do
      output = "Some random output with no test results"
      assert {:error, :parse_failed} = OutputParser.parse_system_test_output(output)
    end

    test "handles output with no file results but valid summary" do
      output = """
      20 tests, 0 failures
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 20
      assert result.file_results == []
    end

    test "handles UTF-8 checkmark characters correctly" do
      output = """
      3 tests, 0 failures
      ✓ PASSED: system_test/utf8_test.exs
      2 tests, 1 failure
      ✗ FAILED: system_test/broken_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert length(result.file_results) == 2
    end
  end
end
