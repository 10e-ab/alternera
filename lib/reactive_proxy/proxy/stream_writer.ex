defmodule ReactiveProxy.Proxy.StreamWriter do
  @moduledoc """
  Per-stream write task for async socket writes.

  ## Problem
  When the streaming callback runs in MintHttp2Pool's process and calls
  `ssl.send` directly, it blocks the pool for ALL streams on that HTTP/2
  connection. This causes head-of-line blocking where one slow client
  degrades performance for all concurrent streams.

  ## Solution
  Spawn a dedicated write task per stream that handles socket writes.
  The callback sends chunks to the task (non-blocking), and the task
  does the blocking ssl.send. This isolates slow clients to their own
  write task without blocking the pool.

  ## Backpressure
  Natural backpressure is maintained through the TCP/SSL stack:
  1. Write task calls ssl.send (blocks if TCP send buffer full)
  2. While blocked, task can't drain its mailbox
  3. Eventually upstream's TCP receive buffer fills
  4. TCP flow control kicks in, upstream slows down

  The write task's mailbox acts as a small buffer (~2-3 chunks typically)
  which smooths out timing variations without causing memory issues.
  """

  require Logger

  @ets_table :stream_writers

  @doc """
  Initialize the ETS table for stream writers.
  Called once at application startup.
  """
  def init do
    case :ets.whereis(@ets_table) do
      :undefined ->
        :ets.new(@ets_table, [
          :named_table,
          :public,
          :set,
          {:read_concurrency, true},
          {:write_concurrency, true}
        ])

      _tid ->
        :ok
    end

    :ok
  end

  @doc """
  Start a writer task for a stream.

  Returns {:ok, writer_pid} on success.
  The writer will handle socket writes until stopped or an error occurs.
  """
  def start_writer(stream_id, socket, socket_type) do
    parent = self()

    {:ok, pid} =
      Task.start_link(fn ->
        writer_loop(parent, stream_id, socket, socket_type, 0)
      end)

    :ets.insert(@ets_table, {stream_id, pid})
    {:ok, pid}
  end

  @doc """
  Send a chunk to the writer for async writing.
  Returns :ok immediately (non-blocking).
  """
  def write_chunk(stream_id, chunk) do
    case :ets.lookup(@ets_table, stream_id) do
      [{^stream_id, pid}] ->
        send(pid, {:write, chunk})
        :ok

      [] ->
        {:error, :no_writer}
    end
  end

  @doc """
  Send the final chunk and stop the writer.
  The writer will write the terminator and exit.
  """
  def write_final_and_stop(stream_id) do
    case :ets.lookup(@ets_table, stream_id) do
      [{^stream_id, pid}] ->
        send(pid, :write_terminator_and_stop)
        :ets.delete(@ets_table, stream_id)
        :ok

      [] ->
        {:error, :no_writer}
    end
  end

  @doc """
  Stop a writer without writing terminator (for error cases).
  """
  def stop_writer(stream_id) do
    case :ets.lookup(@ets_table, stream_id) do
      [{^stream_id, pid}] ->
        send(pid, :stop)
        :ets.delete(@ets_table, stream_id)
        :ok

      [] ->
        :ok
    end
  end

  @doc """
  Check if a writer exists for a stream.
  """
  def writer_exists?(stream_id) do
    :ets.member(@ets_table, stream_id)
  end

  # Writer loop - receives chunks and writes them to socket
  defp writer_loop(parent, stream_id, socket, socket_type, bytes_written) do
    receive do
      {:write, chunk} ->
        case write_chunked(socket, socket_type, chunk) do
          :ok ->
            writer_loop(parent, stream_id, socket, socket_type, bytes_written + byte_size(chunk))

          {:error, reason} ->
            Logger.error(
              "[StreamWriter] Write failed for stream #{inspect(stream_id)}: #{inspect(reason)}"
            )

            send(parent, {:stream_writer_error, stream_id, reason})
            :ets.delete(@ets_table, stream_id)
        end

      :write_terminator_and_stop ->
        write_terminator(socket, socket_type)
        send(parent, {:stream_writer_done, stream_id, bytes_written})

      :stop ->
        send(parent, {:stream_writer_stopped, stream_id, bytes_written})
    end
  end

  # Write chunk in HTTP/1.1 chunked transfer encoding format
  defp write_chunked(socket, socket_type, data) do
    chunk_size = byte_size(data)
    # Format: <size in hex>\r\n<data>\r\n
    chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]

    case socket_type do
      :ssl -> :ssl.send(socket, chunk)
      :gen_tcp -> :gen_tcp.send(socket, chunk)
    end
  end

  # Write terminator for chunked encoding
  defp write_terminator(socket, socket_type) do
    terminator = "0\r\n\r\n"

    case socket_type do
      :ssl -> :ssl.send(socket, terminator)
      :gen_tcp -> :gen_tcp.send(socket, terminator)
    end
  end
end
