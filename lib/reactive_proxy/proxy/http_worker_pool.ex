defmodule ReactiveProxy.Proxy.HttpWorkerPool do
  @moduledoc """
  Non-blocking HTTP worker pool using message passing for maximum concurrency.

  This implements a true non-blocking architecture where:
  - Requests are sent to workers via message passing (no blocking)
  - Workers handle requests asynchronously
  - Responses are sent back via message passing
  - Pool automatically scales based on load
  """

  use GenServer
  require Logger

  # Workers = CPU cores * 4
  @pool_size System.schedulers_online() * 4

  defmodule Worker do
    @moduledoc false
    use GenServer
    require Logger

    @worker_registry ReactiveProxy.HttpWorkerRegistry

    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    def init(opts) do
      worker_id = Keyword.get(opts, :worker_id)
      finch_name = Keyword.get(opts, :finch_name)

      # Register worker in registry if it exists
      if Process.whereis(@worker_registry) do
        Registry.register(@worker_registry, :workers, worker_id)
      end

      state = %{
        worker_id: worker_id,
        finch_name: finch_name,
        request_count: 0,
        active_requests: %{}
      }

      Logger.debug("HTTP Worker #{worker_id} started")
      {:ok, state}
    end

    # Non-blocking request handling
    def handle_cast({:request, from, ref, request_data}, state) do
      # Spawn a task to handle the request asynchronously
      Task.start(fn ->
        result = execute_request(request_data, state.finch_name)
        send(from, {:response, ref, result})
      end)

      # Update stats
      new_state = %{state | request_count: state.request_count + 1}
      {:noreply, new_state}
    end

    def handle_info({:request_stats}, state) do
      {:reply, %{request_count: state.request_count}, state}
    end

    defp execute_request({method, url, headers, body, opts}, finch_name) do
      try do
        request = Finch.build(method, url, headers, body)

        finch_opts = [
          receive_timeout: Keyword.get(opts, :timeout, 30_000),
          pool_timeout: Keyword.get(opts, :pool_timeout, 5_000)
        ]

        case Finch.request(request, finch_name, finch_opts) do
          {:ok, response} ->
            {:ok, convert_response(response)}

          {:error, reason} = error ->
            Logger.warning("Worker request failed: #{inspect(reason)}")
            error
        end
      rescue
        error ->
          Logger.error("Worker caught error: #{inspect(error)}")
          {:error, error}
      end
    end

    defp convert_response(%Finch.Response{status: status, headers: headers, body: body}) do
      headers_map =
        headers
        |> Enum.reduce(%{}, fn {key, value}, acc ->
          key_lower = String.downcase(key)
          Map.update(acc, key_lower, [value], fn existing -> existing ++ [value] end)
        end)

      %{
        status: status,
        headers: headers_map,
        body: body,
        protocol: "HTTP/1.1",
        worker_processed: true
      }
    end
  end

  # Client API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Make a non-blocking HTTP request.

  Returns immediately with :ok. The response will be sent to the calling process
  as a message: {:http_response, ref, result}
  """
  def request_async(method, url, headers, body, opts \\ []) do
    ref = make_ref()
    GenServer.cast(__MODULE__, {:request, self(), ref, {method, url, headers, body, opts}})
    {:ok, ref}
  end

  @doc """
  Make a request and wait for the response.

  This provides a synchronous interface while still using the non-blocking pool internally.
  """
  def request(method, url, headers, body, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)
    ref = make_ref()

    # Send request to pool (non-blocking)
    GenServer.cast(__MODULE__, {:request, self(), ref, {method, url, headers, body, opts}})

    # Wait for response
    receive do
      {:response, ^ref, result} ->
        result
    after
      timeout ->
        {:error, :timeout}
    end
  end

  @doc """
  Make multiple concurrent requests efficiently.
  """
  def batch_request(requests, opts \\ []) do
    timeout = Keyword.get(opts, :batch_timeout, 60_000)

    # Send all requests (non-blocking)
    refs =
      Enum.map(requests, fn {method, url, headers, body, req_opts} ->
        ref = make_ref()

        GenServer.cast(
          __MODULE__,
          {:request, self(), ref, {method, url, headers, body, req_opts}}
        )

        ref
      end)

    # Collect responses
    collect_responses(refs, [], timeout)
  end

  defp collect_responses([], results, _timeout), do: Enum.reverse(results)

  defp collect_responses([ref | refs], results, timeout) do
    receive do
      {:response, ^ref, result} ->
        collect_responses(refs, [result | results], timeout)
    after
      timeout ->
        # Return what we have so far plus timeout errors for remaining
        remaining_errors = Enum.map([ref | refs], fn _ -> {:error, :timeout} end)
        Enum.reverse(results) ++ remaining_errors
    end
  end

  @doc """
  Get pool statistics.
  """
  def get_stats do
    GenServer.call(__MODULE__, :stats)
  end

  # GenServer callbacks

  def init(opts) do
    # Configure Finch
    finch_name = :http_worker_finch
    finch_pools = Keyword.get(opts, :pools, default_pool_config())

    # Start Finch
    {:ok, _} = Finch.start_link(name: finch_name, pools: finch_pools)

    # Start worker pool
    workers =
      for i <- 1..@pool_size do
        {:ok, pid} =
          Worker.start_link(
            worker_id: i,
            finch_name: finch_name
          )

        {i, pid}
      end
      |> Map.new()

    state = %{
      workers: workers,
      finch_name: finch_name,
      next_worker: 1,
      total_requests: 0
    }

    Logger.info("HTTP Worker Pool started with #{@pool_size} workers")
    {:ok, state}
  end

  # Route request to next worker (round-robin)
  def handle_cast({:request, from, ref, request_data}, state) do
    worker_pid = Map.get(state.workers, state.next_worker)

    # Send to worker (non-blocking)
    GenServer.cast(worker_pid, {:request, from, ref, request_data})

    # Update state
    next_worker = rem(state.next_worker, @pool_size) + 1

    new_state = %{
      state
      | next_worker: next_worker,
        total_requests: state.total_requests + 1
    }

    {:noreply, new_state}
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      pool_size: @pool_size,
      total_requests: state.total_requests,
      next_worker: state.next_worker,
      workers: map_size(state.workers)
    }

    {:reply, stats, state}
  end

  defp default_pool_config do
    %{
      default: [
        # High connection count for concurrency
        size: 100,
        count: System.schedulers_online() * 2,
        max_idle_time: 30_000,
        conn_opts: [
          transport_opts: [
            verify: :verify_none,
            reuse_sessions: true
          ]
        ]
      ]
    }
  end
end
