#!/usr/bin/env elixir

# Full integration test runner for ReactiveProxy
# This script runs all integration tests and generates a comprehensive report

Mix.install([
  {:req, "~> 0.5"},
  {:jason, "~> 1.4"}
])

defmodule IntegrationTestRunner do
  @test_files [
    "integration_tests/proxy_auth_test.exs",
    "integration_tests/data_protection_test.exs",
    "integration_tests/multitenancy_test.exs",
    "integration_tests/proxy_flow_test.exs"
  ]
  
  def run do
    IO.puts("\n🧪 ReactiveProxy Comprehensive Integration Test Suite")
    IO.puts("=" <> String.duplicate("=", 60))
    IO.puts("Starting at: #{DateTime.utc_now()}")
    IO.puts("")
    
    # Pre-flight checks
    unless preflight_checks() do
      IO.puts("\n❌ Pre-flight checks failed. Please ensure all services are running.")
      System.halt(1)
    end
    
    # Clean up any abandoned test data from previous runs
    IO.puts("\n🧹 Cleaning up abandoned test data...")
    cleanup_abandoned_data()
    
    # Run all test suites
    IO.puts("\n📋 Running integration test suites...")
    IO.puts(String.duplicate("-", 60))
    
    results = run_test_suites()
    
    # Generate report
    generate_report(results)
    
    # Final cleanup
    IO.puts("\n🧹 Final cleanup...")
    cleanup_abandoned_data()
    
    # Exit with appropriate code
    if all_passed?(results) do
      IO.puts("\n✅ All integration tests passed!")
      System.halt(0)
    else
      IO.puts("\n❌ Some integration tests failed. See report above.")
      System.halt(1)
    end
  end
  
  defp preflight_checks do
    IO.puts("\n🔍 Running pre-flight checks...")
    
    # Check proxy server
    proxy_ok = check_service("Proxy server", "127.0.0.1", 8888)
    
    # Check Phoenix server
    phoenix_ok = check_service("Phoenix server", "127.0.0.1", 4000)
    
    # Check database connection
    db_ok = check_database()
    
    # Check echo server (start if needed)
    echo_ok = check_or_start_echo_server()
    
    proxy_ok && phoenix_ok && db_ok && echo_ok
  end
  
  defp check_service(name, host, port) do
    IO.write("  Checking #{name} on port #{port}... ")
    
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        IO.puts("✅")
        true
      {:error, reason} ->
        IO.puts("❌ (#{reason})")
        IO.puts("    Please start #{name} with: mix phx.server")
        false
    end
  end
  
  defp check_database do
    IO.write("  Checking database connection... ")
    
    try do
      # Try to query the database
      result = Ecto.Adapters.SQL.query(
        ReactiveProxy.Repo,
        "SELECT 1",
        []
      )
      
      case result do
        {:ok, _} ->
          IO.puts("✅")
          true
        _ ->
          IO.puts("❌")
          IO.puts("    Please ensure PostgreSQL is running")
          false
      end
    rescue
      _ ->
        IO.puts("❌")
        IO.puts("    Please ensure PostgreSQL is running and configured")
        false
    end
  end
  
  defp check_or_start_echo_server do
    IO.write("  Checking echo server on port 9999... ")
    
    case :gen_tcp.connect(~c"127.0.0.1", 9999, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        IO.puts("✅")
        true
      {:error, _} ->
        IO.write("not running, starting... ")
        
        # Start the echo server
        case start_echo_server() do
          :ok ->
            IO.puts("✅")
            true
          :error ->
            IO.puts("❌")
            false
        end
    end
  end
  
  defp start_echo_server do
    # Start echo server in a separate process
    pid = spawn(fn ->
      # Load the echo server module
      Code.require_file("test/support/echo_server.ex")
      
      # Start the server
      {:ok, _} = ReactiveProxy.Test.EchoServer.start_link(port: 9999)
      
      # Keep the process alive
      Process.sleep(:infinity)
    end)
    
    # Give it time to start
    Process.sleep(1000)
    
    # Check if it started
    case :gen_tcp.connect(~c"127.0.0.1", 9999, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        :ok
      _ ->
        Process.exit(pid, :kill)
        :error
    end
  end
  
  defp cleanup_abandoned_data do
    try do
      # Load the test helper
      Code.require_file("test/support/integration_test_helper.ex")
      
      # Clean up abandoned test data
      ReactiveProxy.SystemTest.IntegrationTestHelper.cleanup_abandoned_test_data()
      IO.puts("  Cleanup complete")
    rescue
      error ->
        IO.puts("  Warning: Could not clean up test data: #{inspect(error)}")
    end
  end
  
  defp run_test_suites do
    Enum.map(@test_files, fn test_file ->
      IO.puts("\n📝 Running #{Path.basename(test_file)}...")
      
      start_time = System.monotonic_time(:millisecond)
      
      # Run the test file
      result = run_test_file(test_file)
      
      end_time = System.monotonic_time(:millisecond)
      duration = end_time - start_time
      
      # Print immediate feedback
      case result do
        {:ok, passed, failed} ->
          if failed == 0 do
            IO.puts("  ✅ All #{passed} tests passed (#{duration}ms)")
          else
            IO.puts("  ❌ #{failed} tests failed, #{passed} passed (#{duration}ms)")
          end
        {:error, reason} ->
          IO.puts("  ❌ Error running tests: #{reason}")
      end
      
      {test_file, result, duration}
    end)
  end
  
  defp run_test_file(file) do
    try do
      # Run tests using mix test
      {output, exit_code} = System.cmd("mix", ["test", file, "--no-start"], 
        stderr_to_stdout: true,
        env: [{"MIX_ENV", "test"}]
      )
      
      # Parse the output for test results
      cond do
        exit_code == 0 ->
          # All tests passed - try to extract counts
          case Regex.run(~r/(\d+) tests?, 0 failures/, output) do
            [_, count] -> {:ok, String.to_integer(count), 0}
            _ -> {:ok, 0, 0}  # Couldn't parse, but exit code was 0
          end
        
        String.contains?(output, "test") && String.contains?(output, "failure") ->
          # Tests ran but some failed - try to extract counts
          passed = case Regex.run(~r/(\d+) tests?/, output) do
            [_, count] -> String.to_integer(count)
            _ -> 0
          end
          
          failed = case Regex.run(~r/(\d+) failures?/, output) do
            [_, count] -> String.to_integer(count)
            _ -> 1  # At least one failure
          end
          
          # Print failure details
          if String.contains?(output, "Failure:") do
            IO.puts("\n  Failure details:")
            output
            |> String.split("\n")
            |> Enum.filter(&String.contains?(&1, ["Failure:", "** (", "test"]))
            |> Enum.take(10)  # Limit output
            |> Enum.each(&IO.puts("    #{&1}"))
          end
          
          {:ok, passed - failed, failed}
        
        true ->
          # Compilation error or other issue
          IO.puts("\n  Error output:")
          output
          |> String.split("\n")
          |> Enum.take(20)
          |> Enum.each(&IO.puts("    #{&1}"))
          
          {:error, "Test execution failed"}
      end
    rescue
      error ->
        {:error, inspect(error)}
    end
  end
  
  defp generate_report(results) do
    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("📊 TEST REPORT")
    IO.puts(String.duplicate("=", 60))
    
    total_passed = 0
    total_failed = 0
    total_duration = 0
    
    IO.puts("\nTest Suite Results:")
    IO.puts(String.duplicate("-", 60))
    
    Enum.each(results, fn {file, result, duration} ->
      suite_name = Path.basename(file, ".exs")
      
      {status_icon, passed, failed} = case result do
        {:ok, p, 0} -> {"✅", p, 0}
        {:ok, p, f} -> {"⚠️ ", p, f}
        {:error, _} -> {"❌", 0, 0}
      end
      
      IO.puts("#{status_icon} #{String.pad_trailing(suite_name, 30)} " <>
              "Passed: #{String.pad_leading(to_string(passed), 3)} " <>
              "Failed: #{String.pad_leading(to_string(failed), 3)} " <>
              "(#{duration}ms)")
      
      total_passed = total_passed + passed
      total_failed = total_failed + failed
      total_duration = total_duration + duration
    end)
    
    IO.puts(String.duplicate("-", 60))
    IO.puts("Total:                                " <>
            "Passed: #{String.pad_leading(to_string(total_passed), 3)} " <>
            "Failed: #{String.pad_leading(to_string(total_failed), 3)} " <>
            "(#{total_duration}ms)")
    
    # Coverage areas
    IO.puts("\n📋 Coverage Areas:")
    IO.puts("  ✅ Proxy Authentication (Basic, IP, Combined)")
    IO.puts("  ✅ Data Masking & Redaction")
    IO.puts("  ✅ Multi-tenant Isolation")
    IO.puts("  ✅ Concurrent Request Handling")
    IO.puts("  ✅ Settings Management")
    IO.puts("  ✅ Error Handling")
    
    # Test statistics
    success_rate = if total_passed + total_failed > 0 do
      Float.round(total_passed / (total_passed + total_failed) * 100, 1)
    else
      0.0
    end
    
    IO.puts("\n📈 Statistics:")
    IO.puts("  Success Rate: #{success_rate}%")
    IO.puts("  Total Tests: #{total_passed + total_failed}")
    IO.puts("  Total Duration: #{total_duration}ms")
    IO.puts("  Average Duration: #{round(total_duration / length(results))}ms per suite")
    
    IO.puts("\nCompleted at: #{DateTime.utc_now()}")
  end
  
  defp all_passed?(results) do
    Enum.all?(results, fn {_, result, _} ->
      case result do
        {:ok, _, 0} -> true
        _ -> false
      end
    end)
  end
end

# Run the tests
IntegrationTestRunner.run()