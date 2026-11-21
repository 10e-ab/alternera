defmodule AlterneraProxyWeb.Telemetry do
  use Supervisor
  import Telemetry.Metrics

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      # Telemetry poller will execute the given period measurements
      # every 10_000ms. Learn more here: https://hexdocs.pm/telemetry_metrics
      {:telemetry_poller, measurements: periodic_measurements(), period: 10_000}
      # Add reporters as children of your supervision tree.
      # {Telemetry.Metrics.ConsoleReporter, metrics: metrics()}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  def metrics do
    [
      # Phoenix Metrics
      summary("phoenix.endpoint.start.system_time",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.endpoint.stop.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.start.system_time",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.exception.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.router_dispatch.stop.duration",
        tags: [:route],
        unit: {:native, :millisecond}
      ),
      summary("phoenix.socket_connected.duration",
        unit: {:native, :millisecond}
      ),
      sum("phoenix.socket_drain.count"),
      summary("phoenix.channel_joined.duration",
        unit: {:native, :millisecond}
      ),
      summary("phoenix.channel_handled_in.duration",
        tags: [:event],
        unit: {:native, :millisecond}
      ),

      # Database Metrics
      summary("alternera_proxy.repo.query.total_time",
        unit: {:native, :millisecond},
        description: "The sum of the other measurements"
      ),
      summary("alternera_proxy.repo.query.decode_time",
        unit: {:native, :millisecond},
        description: "The time spent decoding the data received from the database"
      ),
      summary("alternera_proxy.repo.query.query_time",
        unit: {:native, :millisecond},
        description: "The time spent executing the query"
      ),
      summary("alternera_proxy.repo.query.queue_time",
        unit: {:native, :millisecond},
        description: "The time spent waiting for a database connection"
      ),
      summary("alternera_proxy.repo.query.idle_time",
        unit: {:native, :millisecond},
        description:
          "The time the connection spent waiting before being checked out for the query"
      ),

      # VM Metrics
      summary("vm.memory.total", unit: {:byte, :kilobyte}),
      summary("vm.total_run_queue_lengths.total"),
      summary("vm.total_run_queue_lengths.cpu"),
      summary("vm.total_run_queue_lengths.io"),

      # Held-bytes budget (`Proxy.HeldBytesBudget`): claims refused by
      # reason, and claims that waited in its line for room
      counter("alternera_proxy.held_bytes_budget.exhausted.requested_bytes",
        tags: [:reason],
        tag_values: &%{reason: Map.get(&1, :reason, :grow)},
        description: "Claims on the held-bytes budget refused, by reason"
      ),
      summary("alternera_proxy.held_bytes_budget.waited.wait_ms",
        tags: [:outcome],
        unit: :millisecond,
        description: "How long claims waited in the held-bytes budget's line"
      ),

      # Uploaded WebAssembly modules compiled on this node, by tenant and
      # reason (`:upload` or `:miss`, a step whose module was not cached;
      # `PluginWasmFramework.UploadedModules`)
      counter("alternera_proxy.wasm_module.compile.duration_ms",
        tags: [:tenant_id, :reason],
        description: "Uploaded WebAssembly modules compiled, by tenant and reason"
      ),
      summary("alternera_proxy.wasm_module.compile.duration_ms",
        tags: [:reason],
        unit: :millisecond,
        description: "How long uploaded WebAssembly modules took to compile"
      ),

      # StreamBuffer Metrics
      counter("alternera_proxy.stream_buffer.message_added.count",
        tags: [:stream_type],
        description: "Total messages added to stream buffers"
      ),
      counter("alternera_proxy.stream_buffer.message_dropped.count",
        tags: [:stream_type, :reason],
        description: "Total messages dropped from stream buffers"
      ),
      counter("alternera_proxy.stream_buffer.batch_sent.count",
        tags: [:stream_type],
        description: "Total batches sent to subscribers"
      ),
      summary("alternera_proxy.stream_buffer.batch_sent.batch_size",
        tags: [:stream_type],
        description: "Size of batches sent to subscribers"
      ),
      last_value("alternera_proxy.stream_buffer.batch_sent.subscribers",
        tags: [:stream_type],
        description: "Number of active subscribers per stream"
      ),
      last_value("alternera_proxy.stream_buffer.subscriber_added.count",
        tags: [:stream_type],
        description: "Current subscriber count per stream type"
      ),

      # Oban Metrics
      summary("oban.job.start.system_time",
        tags: [:worker, :queue],
        unit: {:native, :millisecond},
        description: "System time when job execution started"
      ),
      summary("oban.job.stop.duration",
        tags: [:worker, :queue],
        unit: {:native, :millisecond},
        description: "Time taken to execute job"
      ),
      summary("oban.job.exception.duration",
        tags: [:worker, :queue],
        unit: {:native, :millisecond},
        description: "Time taken before job raised exception"
      ),
      counter("oban.job.start.count",
        tags: [:worker, :queue],
        description: "Total number of jobs started"
      ),
      counter("oban.job.stop.count",
        tags: [:worker, :queue, :state],
        description:
          "Total number of jobs completed (by state: success, failure, cancelled, discard)"
      ),
      counter("oban.job.exception.count",
        tags: [:worker, :queue],
        description: "Total number of jobs that raised exceptions"
      )
    ]
  end

  defp periodic_measurements do
    [
      # A module, function and arguments to be invoked periodically.
      # This function must call :telemetry.execute/3 and a metric must be added above.
      # {AlterneraProxyWeb, :count_users, []}
    ]
  end
end
