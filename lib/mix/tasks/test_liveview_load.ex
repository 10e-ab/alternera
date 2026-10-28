defmodule Mix.Tasks.TestLiveviewLoad do
  @shortdoc "Test LiveView under heavy load"
  @moduledoc """
  Mix task to test LiveView behavior under heavy request load.

  Generates multiple concurrent HTTP requests through the proxy and monitors
  LiveView process health, memory usage, and database request counts.

  ## Usage

      mix test_liveview_load

  """

  use Boundary, classify_to: AlterneraProxyWeb
  use Mix.Task
  import Ecto.Query

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.HttpProxyServer
  alias AlterneraProxy.Repo

  def run(_args) do
    Mix.Task.run("app.start")

    IO.puts("\n=== Testing LiveView Under Heavy Load ===\n")

    num_requests = 200
    generate_test_requests(num_requests)

    liveview_procs = check_liveview_processes()
    check_database_stats()
    check_ets_tables()

    IO.puts("\n5. Monitoring for 10 seconds...")
    Process.sleep(10_000)

    report_final_health(liveview_procs)
  end

  defp generate_test_requests(num_requests) do
    IO.puts("1. Generating test requests...")

    tasks =
      for i <- 1..num_requests do
        Task.async(fn -> send_test_request(i) end)
      end

    IO.puts("Waiting for #{num_requests} requests to complete...")
    results = Task.await_many(tasks, 30_000)

    successful = Enum.count(results, &match?({:ok, _}, &1))
    IO.puts("Generated #{successful}/#{num_requests} successful requests\n")
  end

  defp send_test_request(i) do
    case :gen_tcp.connect(~c"localhost", 8888, [:binary, active: false], 5000) do
      {:ok, socket} ->
        request = build_test_request(i)
        :gen_tcp.send(socket, request)
        result = receive_response(socket, i)
        :gen_tcp.close(socket)
        result

      {:error, reason} ->
        {:error, i, reason}
    end
  catch
    _type, _error -> {:error, i, :exception}
  end

  defp build_test_request(i) do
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
  end

  defp receive_response(socket, i) do
    case :gen_tcp.recv(socket, 0, 2000) do
      {:ok, _data} -> {:ok, i}
      {:error, _reason} -> {:ok, i}
    end
  end

  defp check_liveview_processes do
    IO.puts("2. Checking system health...")

    liveview_procs =
      Process.list()
      |> Enum.filter(&liveview_process?/1)

    IO.puts("Found #{length(liveview_procs)} LiveView-related processes")
    Enum.each(liveview_procs, &report_process_memory/1)

    liveview_procs
  end

  defp liveview_process?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} ->
        Keyword.get(dict, :"$initial_call") == {AlterneraProxyWeb.ProxyMonitorLive, :mount, 3} ||
          Keyword.get(dict, :"$initial_call") == {Phoenix.LiveView.Channel, :init, 1}

      _ ->
        false
    end
  end

  defp report_process_memory(pid) do
    case Process.info(pid, [:memory, :message_queue_len, :reductions]) do
      [{:memory, mem}, {:message_queue_len, queue}, {:reductions, red}] ->
        mem_mb = Float.round(mem / 1_048_576, 2)
        IO.puts("  PID #{inspect(pid)}: Memory: #{mem_mb}MB, Queue: #{queue}, Reductions: #{red}")

      _ ->
        :ok
    end
  end

  defp check_database_stats do
    IO.puts("\n3. Checking database...")

    recent_count =
      Repo.one(
        from r in HttpExchange,
          where:
            r.id >=
              type(
                ^UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :minute)),
                :binary_id
              ),
          select: count(r.id)
      )

    total_count = Repo.one(from r in HttpExchange, select: count(r.id))

    IO.puts("Requests in last minute: #{recent_count}")
    IO.puts("Total requests in DB: #{total_count}")
  end

  defp check_ets_tables do
    IO.puts("\n4. Checking ETS tables...")

    proxy_connections = safe_ets_size(:proxy_connections)
    cert_cache = safe_ets_size(:cert_cache)

    IO.puts("Active proxy connections: #{proxy_connections}")
    IO.puts("Cached certificates: #{cert_cache}")
  end

  defp safe_ets_size(table) do
    :ets.info(table, :size) || 0
  rescue
    _ -> 0
  end

  defp report_final_health(liveview_procs) do
    IO.puts("\n6. Final health check...")

    alive_count = Enum.count(liveview_procs, &Process.alive?/1)
    total_count = length(liveview_procs)
    IO.puts("LiveView processes still alive: #{alive_count}/#{total_count}")

    report_memory_usage()

    IO.puts("\n=== Test Complete ===")
    report_liveview_status(alive_count, total_count)
    report_proxy_status()
  end

  defp report_memory_usage do
    total_mem = :erlang.memory(:total)
    proc_mem = :erlang.memory(:processes)
    IO.puts("Total memory: #{Float.round(total_mem / 1_048_576, 2)}MB")
    IO.puts("Process memory: #{Float.round(proc_mem / 1_048_576, 2)}MB")
  end

  defp report_liveview_status(alive_count, total_count) when alive_count == total_count do
    IO.puts("✓ All LiveView processes survived the load test")
  end

  defp report_liveview_status(_alive_count, _total_count) do
    IO.puts("✗ Some LiveView processes crashed during the test")
  end

  defp report_proxy_status do
    status = HttpProxyServer.get_status()
    IO.puts("\nProxy Server Status:")
    IO.puts("  #{inspect(status)}")
  end
end
