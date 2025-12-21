defmodule Mix.Tasks.TestLiveviewLoad do
  @shortdoc "Test LiveView under heavy load"
  @moduledoc """
  Mix task to test LiveView behavior under heavy request load.

  Generates multiple concurrent HTTP requests through the proxy and monitors
  LiveView process health, memory usage, and database request counts.

  ## Usage

      mix test_liveview_load

  """
  use Mix.Task
  require Logger
  import Ecto.Query

  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Repo

  def run(_args) do
    Mix.Task.run("app.start")

    IO.puts("\n=== Testing LiveView Under Heavy Load ===\n")

    # First, generate some test requests
    IO.puts("1. Generating test requests...")

    num_requests = 200

    tasks =
      for i <- 1..num_requests do
        Task.async(fn ->
          try do
            # Create a test request via the proxy
            case :gen_tcp.connect(~c"localhost", 8888, [:binary, active: false], 5000) do
              {:ok, socket} ->
                # Send different types of requests
                request =
                  case rem(i, 4) do
                    0 ->
                      "GET http://httpbin.org/status/200 HTTP/1.1\r\nHost: httpbin.org\r\n\r\n"

                    1 ->
                      "POST http://httpbin.org/post HTTP/1.1\r\nHost: httpbin.org\r\nContent-Length: 13\r\n\r\n{\"test\":true}"

                    2 ->
                      "GET http://httpbin.org/status/404 HTTP/1.1\r\nHost: httpbin.org\r\n\r\n"

                    3 ->
                      "GET http://httpbin.org/delay/0.1 HTTP/1.1\r\nHost: httpbin.org\r\n\r\n"
                  end

                :gen_tcp.send(socket, request)

                # Try to receive response (don't wait too long)
                case :gen_tcp.recv(socket, 0, 2000) do
                  {:ok, _data} ->
                    :gen_tcp.close(socket)
                    {:ok, i}

                  {:error, _reason} ->
                    :gen_tcp.close(socket)
                    {:ok, i}
                end

              {:error, reason} ->
                {:error, i, reason}
            end
          catch
            _type, _error ->
              {:error, i, :exception}
          end
        end)
      end

    IO.puts("Waiting for #{num_requests} requests to complete...")
    results = Task.await_many(tasks, 30_000)

    successful =
      Enum.count(results, fn
        {:ok, _} -> true
        _ -> false
      end)

    IO.puts("Generated #{successful}/#{num_requests} successful requests\n")

    # Now check memory and process info
    IO.puts("2. Checking system health...")

    # Get LiveView processes
    liveview_procs =
      Process.list()
      |> Enum.filter(fn pid ->
        case Process.info(pid, :dictionary) do
          {:dictionary, dict} ->
            # Check if this is a LiveView process
            Keyword.get(dict, :"$initial_call") == {ReactiveProxyWeb.ProxyMonitorLive, :mount, 3} ||
              Keyword.get(dict, :"$initial_call") == {Phoenix.LiveView.Channel, :init, 1}

          _ ->
            false
        end
      end)

    IO.puts("Found #{length(liveview_procs)} LiveView-related processes")

    # Check memory usage of LiveView processes
    Enum.each(liveview_procs, fn pid ->
      case Process.info(pid, [:memory, :message_queue_len, :reductions]) do
        [{:memory, mem}, {:message_queue_len, queue}, {:reductions, red}] ->
          mem_mb = Float.round(mem / 1_048_576, 2)

          IO.puts(
            "  PID #{inspect(pid)}: Memory: #{mem_mb}MB, Queue: #{queue}, Reductions: #{red}"
          )

        _ ->
          :ok
      end
    end)

    # Check database for requests
    IO.puts("\n3. Checking database...")

    recent_count =
      Repo.one(
        from r in HttpExchange,
          where: r.requested_at > ago(1, "minute"),
          select: count(r.id)
      )

    total_count =
      Repo.one(
        from r in HttpExchange,
          select: count(r.id)
      )

    IO.puts("Requests in last minute: #{recent_count}")
    IO.puts("Total requests in DB: #{total_count}")

    # Check ETS tables
    IO.puts("\n4. Checking ETS tables...")

    proxy_connections =
      try do
        :ets.info(:proxy_connections, :size) || 0
      rescue
        _ -> 0
      end

    cert_cache =
      try do
        :ets.info(:cert_cache, :size) || 0
      rescue
        _ -> 0
      end

    IO.puts("Active proxy connections: #{proxy_connections}")
    IO.puts("Cached certificates: #{cert_cache}")

    # Monitor for a bit
    IO.puts("\n5. Monitoring for 10 seconds...")
    Process.sleep(10_000)

    # Final health check
    IO.puts("\n6. Final health check...")

    # Check if LiveView processes are still alive
    alive_count = Enum.count(liveview_procs, &Process.alive?/1)
    IO.puts("LiveView processes still alive: #{alive_count}/#{length(liveview_procs)}")

    # Memory after load
    total_mem = :erlang.memory(:total)
    proc_mem = :erlang.memory(:processes)
    IO.puts("Total memory: #{Float.round(total_mem / 1_048_576, 2)}MB")
    IO.puts("Process memory: #{Float.round(proc_mem / 1_048_576, 2)}MB")

    IO.puts("\n=== Test Complete ===")

    if alive_count == length(liveview_procs) do
      IO.puts("✓ All LiveView processes survived the load test")
    else
      IO.puts("✗ Some LiveView processes crashed during the test")
    end

    # Check proxy server status
    status = HttpProxyServer.get_status()
    IO.puts("\nProxy Server Status:")
    IO.puts("  #{inspect(status)}")
  end
end
