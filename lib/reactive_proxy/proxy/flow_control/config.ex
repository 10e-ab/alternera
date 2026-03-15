defmodule ReactiveProxy.Proxy.FlowControl.Config do
  alias ReactiveProxy.Proxy.MemoryPressure

  @moduledoc """
  Configuration for HTTP/2 flow control.

  Provides Cowboy-inspired flow control settings for managing backpressure
  between upstream servers and downstream clients.

  ## Configuration

  Settings can be customized via application config. All values are in **bytes**:

      config :reactive_proxy, :http2_flow_control,
        connection_window_update_threshold_bytes: 163_840,   # 160KB
        stream_window_update_threshold_bytes: 163_840,       # 160KB
        max_connection_buffer_size_bytes: 16_000_000,        # 16MB
        max_stream_buffer_size_bytes: 8_000_000,             # 8MB
        writer_high_watermark_bytes: 524_288,          # 512KB
        writer_low_watermark_bytes: 65_536,            # 64KB
        write_batch_threshold_bytes: 65_536                  # 64KB

  ## Memory Bounds

  | Component             | Config Key                    | Default |
  |-----------------------|-------------------------------|---------|
  | Connection total      | max_connection_buffer_size_bytes    | 16MB    |
  | Per-stream            | max_stream_buffer_size_bytes        | 8MB     |
  | Writer buffer         | writer_high_watermark_bytes   | 512KB   |
  | Write batch           | write_batch_threshold_bytes         | 64KB    |
  | Inbound window target | max_inbound_window_bytes            | 1MB     |

  ## Threshold-Based WINDOW_UPDATE

  Instead of sending WINDOW_UPDATE for every DATA frame, we accumulate
  received bytes and only acknowledge when the threshold is reached.
  This reduces syscall overhead and is the approach used by Cowboy.
  """

  @defaults %{
    # WINDOW_UPDATE thresholds (bytes)
    # MUST be <= initial window size (64KB) to avoid deadlock
    # 32KB gives some batching while staying well under the limit
    # 32KB
    connection_window_update_threshold_bytes: 32_768,
    # 32KB
    stream_window_update_threshold_bytes: 32_768,

    # Buffer limits (bytes) for backpressure
    # When buffer exceeds this, stop acknowledging to apply upstream pressure
    # 16MB total across all streams
    max_connection_buffer_size_bytes: 16_000_000,
    # 8MB per stream
    max_stream_buffer_size_bytes: 8_000_000,

    # Max inbound receive window for both connection and stream level.
    # Grown dynamically once data starts flowing, not at connect time.
    # Must be well below max_connection_buffer_size_bytes to avoid triggering
    # the buffer alarm (16MB). 1MB gives ~16x headroom.
    # 1MB
    max_inbound_window_bytes: 1_048_576,

    # Writer watermarks (bytes)
    # Signal pause to pool when buffer exceeds high watermark
    # 512KB
    writer_high_watermark_bytes: 524_288,
    # Signal resume when buffer drops below low watermark
    # 64KB
    writer_low_watermark_bytes: 65_536,

    # Write batching (bytes)
    # Accumulate frames up to this size before flushing to socket
    # 64KB
    write_batch_threshold_bytes: 65_536,
    # Max delay before flushing - currently unused, flush on empty mailbox
    # milliseconds (not bytes)
    write_batch_max_delay_ms: 10,

    # Flow control timeout for H2 stream writers (milliseconds).
    # How long a writer waits for WINDOW_UPDATE before sending RST_STREAM.
    # Higher values tolerate slow clients; lower values free resources faster.
    flow_control_timeout_ms: 30_000
  }

  @doc """
  Get a specific configuration value.

  ## Examples

      iex> Config.get(:stream_window_update_threshold_bytes)
      32_768
  """
  @spec get(atom()) :: term()
  def get(key) when is_atom(key) do
    Map.get(config(), key)
  end

  @doc """
  Get all configuration as a map.

  Merges defaults with any application configuration overrides.
  """
  @spec config() :: map()
  def config do
    app_config = Application.get_env(:reactive_proxy, :http2_flow_control, %{})

    # Handle both map and keyword list formats
    overrides =
      case app_config do
        map when is_map(map) -> map
        list when is_list(list) -> Map.new(list)
        _ -> %{}
      end

    Map.merge(@defaults, overrides)
  end

  @doc """
  Get the default configuration (ignoring application overrides).
  """
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc """
  Get the current adaptive inbound window size.

  Reads the value written by `ReactiveProxy.Proxy.MemoryPressure` via `:persistent_term`.
  Falls back to the static `max_inbound_window_bytes` config if `MemoryPressure` has not
  started yet (safe during startup ordering).
  """
  @spec effective_window_bytes() :: non_neg_integer()
  def effective_window_bytes do
    :persistent_term.get(
      MemoryPressure.term_key(),
      get(:max_inbound_window_bytes)
    )
  end

  @doc """
  Check if connection buffer is alarmed (exceeded limit).

  Returns true when buffer_size >= max_connection_buffer_size_bytes,
  which should trigger pausing of WINDOW_UPDATE acknowledgments.
  """
  @spec connection_alarmed?(non_neg_integer()) :: boolean()
  def connection_alarmed?(buffer_size) when is_integer(buffer_size) do
    buffer_size >= get(:max_connection_buffer_size_bytes)
  end

  @doc """
  Check if stream buffer is alarmed (exceeded limit).
  """
  @spec stream_alarmed?(non_neg_integer()) :: boolean()
  def stream_alarmed?(buffer_size) when is_integer(buffer_size) do
    buffer_size >= get(:max_stream_buffer_size_bytes)
  end

  @doc """
  Check if pending bytes exceed the stream WINDOW_UPDATE threshold.
  """
  @spec should_acknowledge_stream?(non_neg_integer()) :: boolean()
  def should_acknowledge_stream?(pending_bytes) when is_integer(pending_bytes) do
    pending_bytes >= get(:stream_window_update_threshold_bytes)
  end

  @doc """
  Check if pending bytes exceed the connection WINDOW_UPDATE threshold.
  """
  @spec should_acknowledge_connection?(non_neg_integer()) :: boolean()
  def should_acknowledge_connection?(pending_bytes) when is_integer(pending_bytes) do
    pending_bytes >= get(:connection_window_update_threshold_bytes)
  end

  @doc """
  Calculate the alarm clear threshold (75% of max).

  Buffer alarm is cleared when buffer drops below this level,
  providing hysteresis to prevent oscillation.
  """
  @spec alarm_clear_threshold() :: non_neg_integer()
  def alarm_clear_threshold do
    trunc(get(:max_connection_buffer_size_bytes) * 0.75)
  end
end
