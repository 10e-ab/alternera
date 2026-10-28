defmodule AlterneraProxy.Observatory.OutputParserTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Observatory.OutputParser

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

    test "returns test_results key in parsed output" do
      output = """
      Running: system_test/basic_test.exs
      ..
      2 tests, 0 failures
      ✓ PASSED: system_test/basic_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert is_list(result.test_results)
    end

    test "returns empty test_results when no failures" do
      output = """
      Running: system_test/basic_test.exs
      ..
      2 tests, 0 failures
      ✓ PASSED: system_test/basic_test.exs
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.test_results == []
    end
  end

  describe "parse_test_failures/1" do
    test "parses a single assertion failure" do
      output = """
      Running: system_test/body_handling_test.exs
      ---
      Running ExUnit with seed: 908473, max_cases: 4

      *

        1) test binary content handling handles image-like binary data (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:383
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:405: (test)

      Finished in 0.4 seconds (0.00s async, 0.4s sync)
      1 test, 1 failure
      ✗ FAILED: system_test/body_handling_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 1
      [failure] = results

      assert failure.test_name == "binary content handling handles image-like binary data"
      assert failure.test_file == "system_test/body_handling_test.exs:383"
      assert failure.status == :fail
      assert failure.error_message =~ "Assertion with == failed"
      assert failure.error_message =~ "left:  502"
      assert failure.error_message =~ "right: 200"
      assert failure.stacktrace =~ "system_test/body_handling_test.exs:405"
    end

    test "parses multiple failures in the same file" do
      output = """
      Running: system_test/body_handling_test.exs
      ---
      Running ExUnit with seed: 908473, max_cases: 4

        1) test binary content handles image data (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:383
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:405: (test)

        2) test empty body handles HEAD request (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:469
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:488: (test)

        3) test content type detects form-urlencoded (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:285
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:309: (test)

      Finished in 0.4 seconds (0.00s async, 0.4s sync)
      3 tests, 3 failures
      ✗ FAILED: system_test/body_handling_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 3

      assert Enum.at(results, 0).test_name == "binary content handles image data"
      assert Enum.at(results, 1).test_name == "empty body handles HEAD request"
      assert Enum.at(results, 2).test_name == "content type detects form-urlencoded"

      assert Enum.all?(results, &(&1.status == :fail))
    end

    test "parses failures across multiple files" do
      output = """
      Running: system_test/first_test.exs
      ---
      Running ExUnit with seed: 12345, max_cases: 4

        1) test feature A works (AlterneraProxy.SystemTest.FirstTest)
           system_test/first_test.exs:10
           Assertion with == failed
           code:  assert result == :ok
           left:  :error
           right: :ok
           stacktrace:
             system_test/first_test.exs:15: (test)

      1 test, 1 failure
      ✗ FAILED: system_test/first_test.exs

      Running: system_test/second_test.exs
      ---
      Running ExUnit with seed: 67890, max_cases: 4

        1) test feature B works (AlterneraProxy.SystemTest.SecondTest)
           system_test/second_test.exs:20
           Assertion with == failed
           code:  assert status == 200
           left:  404
           right: 200
           stacktrace:
             system_test/second_test.exs:25: (test)

      1 test, 1 failure
      ✗ FAILED: system_test/second_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 2
      assert Enum.at(results, 0).test_file == "system_test/first_test.exs:10"
      assert Enum.at(results, 1).test_file == "system_test/second_test.exs:20"
    end

    test "parses runtime error failure" do
      output = """
      Running: system_test/crash_test.exs
      ---

        1) test something crashes (AlterneraProxy.SystemTest.CrashTest)
           system_test/crash_test.exs:10
           ** (RuntimeError) something went wrong
           stacktrace:
             system_test/crash_test.exs:15: (test)

      1 test, 1 failure
      ✗ FAILED: system_test/crash_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 1
      [failure] = results

      assert failure.test_name == "something crashes"
      assert failure.status == :error
      assert failure.error_message =~ "** (RuntimeError) something went wrong"
      assert failure.stacktrace =~ "system_test/crash_test.exs:15"
    end

    test "parses match error failure" do
      output = """
      Running: system_test/match_test.exs
      ---

        1) test pattern matching works (AlterneraProxy.SystemTest.MatchTest)
           system_test/match_test.exs:5
           match (=) failed
           code:  assert {:ok, value} = result
           left:  {:ok, value}
           right: {:error, :not_found}
           stacktrace:
             system_test/match_test.exs:10: (test)

      1 test, 1 failure
      ✗ FAILED: system_test/match_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 1
      [failure] = results

      assert failure.test_name == "pattern matching works"
      assert failure.status == :fail
      assert failure.error_message =~ "match (=) failed"
    end

    test "returns empty list when no failures" do
      output = """
      Running: system_test/passing_test.exs
      ---
      Running ExUnit with seed: 12345, max_cases: 4

      ...
      Finished in 0.1 seconds (0.00s async, 0.1s sync)
      3 tests, 0 failures
      ✓ PASSED: system_test/passing_test.exs
      """

      results = OutputParser.parse_test_failures(output)
      assert results == []
    end

    test "returns empty list for nil input" do
      assert OutputParser.parse_test_failures(nil) == []
    end

    test "handles failure without stacktrace" do
      output = """
      Running: system_test/no_trace_test.exs
      ---

        1) test something fails (AlterneraProxy.SystemTest.NoTraceTest)
           system_test/no_trace_test.exs:5
           Assertion with == failed
           code:  assert 1 == 2
           left:  1
           right: 2

      1 test, 1 failure
      ✗ FAILED: system_test/no_trace_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 1
      [failure] = results

      assert failure.test_name == "something fails"
      assert failure.error_message =~ "Assertion with == failed"
      assert failure.stacktrace == nil
    end

    test "parses real-world ExUnit output from system test report" do
      # Based on actual system_test_20260218_172518.log format
      output = """
      Running: system_test/body_handling_test.exs
      ---
      Running ExUnit with seed: 908473, max_cases: 4

      *

        1) test binary content handling handles image-like binary data (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:383
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:405: (test)



        2) test empty body handling handles HEAD request (no body in response) (AlterneraProxy.SystemTest.BodyHandlingTest)
           system_test/body_handling_test.exs:469
           Assertion with == failed
           code:  assert response.status == 200
           left:  502
           right: 200
           stacktrace:
             system_test/body_handling_test.exs:488: (test)

      Finished in 0.4 seconds (0.00s async, 0.4s sync)
      19 tests, 18 failures, 1 skipped
      ✗ FAILED: system_test/body_handling_test.exs

      =======================
      System Test Results
      =======================

      Individual Tests:
        Passed:  0
        Failed:  18
        Skipped: 1
        Total:   19
      """

      assert {:ok, result} = OutputParser.parse_system_test_output(output)
      assert result.total == 19
      assert result.failed == 18

      # Verify test_results are parsed
      assert length(result.test_results) == 2

      first = Enum.at(result.test_results, 0)
      assert first.test_name == "binary content handling handles image-like binary data"
      assert first.test_file == "system_test/body_handling_test.exs:383"
      assert first.status == :fail
      assert first.error_message =~ "Assertion with == failed"

      second = Enum.at(result.test_results, 1)
      assert second.test_name == "empty body handling handles HEAD request (no body in response)"
    end

    test "truncates very large error messages" do
      long_message = String.duplicate("x", 15_000)

      output = """
      Running: system_test/big_test.exs
      ---

        1) test large output (AlterneraProxy.SystemTest.BigTest)
           system_test/big_test.exs:5
           #{long_message}
           stacktrace:
             system_test/big_test.exs:10: (test)

      1 test, 1 failure
      ✗ FAILED: system_test/big_test.exs
      """

      results = OutputParser.parse_test_failures(output)

      assert length(results) == 1
      [failure] = results

      # Error message should be truncated to ~10KB
      assert byte_size(failure.error_message) <= 10_020
      assert String.ends_with?(failure.error_message, "... [truncated]")
    end
  end
end
