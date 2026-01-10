#!/usr/bin/env elixir

# =============================================================================
# Unified Load Test Script
# =============================================================================
#
# Usage:
#   elixir scripts/load_test.exs --protocol http
#   elixir scripts/load_test.exs --protocol https
#   elixir scripts/load_test.exs --protocol http2
#
# Or via the shell wrapper:
#   ./scripts/run_load_test.sh http
#   ./scripts/run_load_test.sh https
#   ./scripts/run_load_test.sh http2
# =============================================================================

# Parse command line arguments
{opts, _, _} =
  OptionParser.parse(System.argv(),
    strict: [protocol: :string, help: :boolean],
    aliases: [p: :protocol, h: :help]
  )

if opts[:help] do
  IO.puts("""
  Load Test Script - Compare direct vs proxy performance

  Usage:
    elixir scripts/load_test.exs --protocol <protocol>

  Options:
    -p, --protocol   Protocol to test: http, https, or http2 (required)
    -h, --help       Show this help message

  Examples:
    elixir scripts/load_test.exs --protocol http
    elixir scripts/load_test.exs -p https
  """)

  System.halt(0)
end

protocol =
  case opts[:protocol] do
    "http" -> :http
    "https" -> :https
    "http2" -> :http2
    nil ->
      IO.puts("Error: --protocol is required. Use --help for usage.")
      System.halt(1)
    other ->
      IO.puts("Error: Invalid protocol '#{other}'. Must be http, https, or http2.")
      System.halt(1)
  end

# Install all dependencies (union of all protocols)
# Using Mint directly for all HTTP clients (no Req/Finch to avoid pool leaks)
Mix.install([
  {:mint, "~> 1.6"},
  {:jason, "~> 1.4"},
  {:castore, "~> 1.0"},
  {:telemetry, "~> 1.0"},
  {:bandit, "~> 1.0"},
  {:plug, "~> 1.15"},
  {:x509, "~> 0.8"}
])

# Load shared modules
script_dir = Path.dirname(__ENV__.file)
Code.require_file("load_test/setup.exs", script_dir)
Code.require_file("load_test/common.exs", script_dir)
Code.require_file("load_test/mock_server.exs", script_dir)
Code.require_file("load_test/connection_tracker.exs", script_dir)
Code.require_file("load_test/http1_client.exs", script_dir)
Code.require_file("load_test/http2_client.exs", script_dir)

# Check if load test IP interface is configured (can we bind to 127.0.0.4?)
load_test_ip = LoadTest.Setup.load_test_ip()
load_test_ip_tuple = LoadTest.Setup.load_test_ip_tuple()

case :gen_tcp.listen(0, [ip: load_test_ip_tuple]) do
  {:ok, socket} ->
    :gen_tcp.close(socket)

  {:error, :eaddrnotavail} ->
    IO.puts("""

    #{IO.ANSI.red()}Error: Load test IP #{load_test_ip} is not configured#{IO.ANSI.reset()}

    Please run the setup script first:
      ./scripts/setup_load_test.sh

    This creates the loopback alias and load test tenant.
    """)
    System.halt(1)

  {:error, reason} ->
    IO.puts("""

    #{IO.ANSI.yellow()}Warning: Could not verify load test IP #{load_test_ip}: #{inspect(reason)}#{IO.ANSI.reset()}
    """)
    :ok
end

# =============================================================================
# Protocol-specific scenarios
# =============================================================================

defmodule LoadTest.Scenarios do
  @moduledoc """
  Protocol-specific test scenarios.
  Each scenario is: {name, concurrency, total_requests, num_ports}
  """

  def for_protocol(:http) do
    [
      {"Light load", 10, 50, 10},
      {"Medium load", 25, 100, 25},
      {"Heavy load", 50, 200, 50},
      {"Very heavy load", 100, 1200, 100},
      {"Ultra extreme load", 1000, 1000, 100}
    ]
  end

  def for_protocol(:https) do
    [
      {"Light load", 10, 50, 10},
      {"Medium load", 25, 100, 10},
      {"Heavy load", 50, 200, 10},
      {"Very heavy load", 100, 1200, 50},
      {"Ultra extreme load", 1000, 10000, 100}
    ]
  end

  def for_protocol(:http2) do
    # HTTP/2 scenarios: workers are assigned to specific ports
    # Each worker creates ONE connection to their assigned port
    # Total connections = concurrency (since each worker → one port)
    # Multiplex ratio = requests / connections
    [
      # 10 workers, 10 ports = 10 connections, 100 requests = 10x multiplex
      {"Light load", 10, 100, 10},
      # 20 workers, 10 ports = 20 connections, 500 requests = 25x multiplex
      {"Medium load", 20, 500, 10},
      # 30 workers, 10 ports = 30 connections, 1000 requests = 33x multiplex
      {"Heavy load", 30, 1000, 10},
      # 50 workers, 10 ports = 50 connections, 2000 requests = 40x multiplex
      {"Very heavy load", 50, 2000, 10},
      # 100 workers, 10 ports = 100 connections, 5000 requests = 50x multiplex
      {"Ultra extreme load", 100, 5000, 10}
    ]
  end
end

# =============================================================================
# Main Load Test Runner
# =============================================================================

defmodule LoadTest.Runner do
  alias LoadTest.Common
  alias LoadTest.MockServer
  alias LoadTest.ConnectionTracker.Http1, as: Http1Tracker
  alias LoadTest.ConnectionTracker.Http2, as: Http2Tracker
  alias LoadTest.Http1Client
  alias LoadTest.Http2Client
  alias LoadTest.Scenarios

  def run(protocol) do
    title = protocol_title(protocol)
    IO.puts("\n🚀 ReactiveProxy #{title} Load Test")
    IO.puts(String.duplicate("=", 60))

    if protocol == :http2 do
      IO.puts("Testing HTTP/2 client → proxy connections using Mint")
    end

    # Start mock servers
    {:ok, ports} = MockServer.start(protocol)
    base_port = MockServer.default_base_port(protocol)

    IO.puts("Target: localhost ports #{base_port}-#{base_port + length(ports) - 1}")

    # Brief pause to let servers fully initialize
    Process.sleep(500)

    # Start connection tracking
    start_tracker(protocol)

    # Check if proxy is available
    proxy_available = Common.check_proxy()

    if not proxy_available do
      IO.puts("⚠️  Warning: Proxy server not running on port #{Common.proxy_port()}")
      IO.puts("   Only direct tests will be run")
    end

    # Run tests
    IO.puts("\n📊 Running #{title} load tests...")
    IO.puts(String.duplicate("-", 60))

    scenarios = Scenarios.for_protocol(protocol)

    results =
      Enum.map(scenarios, fn {name, concurrency, total, num_ports} ->
        IO.puts(
          "\n🔄 Testing: #{name} (#{concurrency} concurrent, #{total} requests, #{num_ports} ports)"
        )

        # Run direct test
        direct_label = if protocol == :http2, do: "Direct HTTP/2", else: "Direct #{title}"
        IO.puts("   └─ #{direct_label} connection...")
        direct_results = run_scenario(protocol, concurrency, total, num_ports, :direct, ports)

        # Run proxy test if available
        proxy_results =
          if proxy_available do
            proxy_label =
              case protocol do
                :http -> "Through proxy..."
                :https -> "Through proxy (CONNECT tunnel)..."
                :http2 -> "HTTP/2 through proxy to mock servers..."
              end

            IO.puts("   └─ #{proxy_label}")
            run_scenario(protocol, concurrency, total, num_ports, :proxy, ports)
          else
            nil
          end

        # Cleanup between scenarios to prevent file descriptor exhaustion
        :erlang.garbage_collect()
        Process.sleep(500)

        {name, concurrency, total, num_ports, direct_results, proxy_results}
      end)

    # Display results
    display_results(protocol, results, proxy_available, base_port, length(ports))

    IO.puts("\n✅ #{title} Load test completed")
  end

  defp protocol_title(:http), do: "HTTP"
  defp protocol_title(:https), do: "HTTPS"
  defp protocol_title(:http2), do: "HTTP/2 Inbound"

  defp start_tracker(:http) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:https) do
    Http1Tracker.start_link()
    Http1Tracker.attach_telemetry()
  end

  defp start_tracker(:http2) do
    Http2Tracker.start_link()
    Http2Tracker.attach_telemetry()
  end

  defp run_scenario(:http, concurrency, total, num_ports, mode, ports) do
    Http1Client.run_scenario(:http, concurrency, total, num_ports, mode, ports)
  end

  defp run_scenario(:https, concurrency, total, num_ports, mode, ports) do
    Http1Client.run_scenario(:https, concurrency, total, num_ports, mode, ports)
  end

  defp run_scenario(:http2, concurrency, total, num_ports, mode, ports) do
    active_ports = Enum.take(ports, num_ports)
    Http2Client.run_scenario(concurrency, total, mode, active_ports)
  end

  defp display_results(protocol, results, proxy_available, base_port, num_ports) do
    Common.display_header(protocol)

    Enum.each(results, fn {name, concurrency, total, scenario_num_ports, direct, proxy} ->
      Common.display_scenario_header(name, concurrency, total, scenario_num_ports)
      Common.display_table_header(protocol)

      if proxy_available and proxy do
        Common.display_basic_metrics(direct, proxy)
        display_protocol_specific_stats(protocol, direct, proxy)
      else
        Common.display_no_proxy_metrics(direct)
        display_no_proxy_protocol_stats(protocol, direct)
      end

      # Error details
      direct_label =
        case protocol do
          :http -> "Direct HTTP"
          :https -> "Direct HTTPS"
          :http2 -> "Direct HTTP/2"
        end

      Common.display_errors(direct_label, direct)

      if proxy_available and proxy != nil do
        Common.display_errors("Proxy", proxy)
      end
    end)

    IO.puts("\n" <> String.duplicate("=", 100))

    if proxy_available do
      display_summary(protocol, base_port, num_ports)
    end
  end

  defp display_protocol_specific_stats(:http, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:https, direct, proxy) do
    Http1Client.display_connection_stats(direct, proxy)
  end

  defp display_protocol_specific_stats(:http2, direct, proxy) do
    Http2Client.display_h2_stats(direct, proxy)
  end

  defp display_no_proxy_protocol_stats(:http, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:https, direct) do
    Http1Client.display_no_proxy_connection_stats(direct)
  end

  defp display_no_proxy_protocol_stats(:http2, direct) do
    Http2Client.display_no_proxy_h2_stats(direct)
  end

  defp display_summary(:http, _base_port, _num_ports) do
    Http1Client.display_summary(:http)
  end

  defp display_summary(:https, _base_port, _num_ports) do
    Http1Client.display_summary(:https)
  end

  defp display_summary(:http2, base_port, num_ports) do
    Http2Client.display_summary(base_port, num_ports)
  end
end

# Run the test with the specified protocol
LoadTest.Runner.run(protocol)
