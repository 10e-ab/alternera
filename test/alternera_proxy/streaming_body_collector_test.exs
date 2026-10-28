defmodule AlterneraProxy.StreamingBodyCollectorTest do
  use AlterneraProxy.DataCase, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.Compression
  alias AlterneraProxy.StreamingBodyCollector

  describe "add_chunk/2 with a br or zstd body" do
    for {coding, opts} <- [{"br", [brotli_quality: 5]}, {"zstd", []}] do
      test "#{coding}: a chunk that inflates past the decode ceiling stops the collection" do
        {:ok, chunk} =
          Compression.compress(
            :binary.copy(<<0>>, 64 * 1024 * 1024),
            unquote(coding),
            unquote(opts)
          )

        assert byte_size(chunk) < 16 * 1024

        collector =
          StreamingBodyCollector.start_collection("rec-1", content_encoding: unquote(coding))

        # The test env runs at `level: :none`; a module level lets the warning
        # through without a global `Logger.configure/1`.
        Logger.put_module_level(StreamingBodyCollector, :warning)
        on_exit(fn -> Logger.delete_module_level(StreamingBodyCollector) end)

        {result, log} = with_log(fn -> StreamingBodyCollector.add_chunk(collector, chunk) end)

        assert {:stop_collecting, :decompressed_too_large, collector} = result
        assert log =~ "decode ceiling"
        assert collector.current_size == 0
        assert collector.original_size == byte_size(chunk)

        # Later chunks are counted, never decoded or stored.
        assert {:ok, collector} = StreamingBodyCollector.add_chunk(collector, "more wire bytes")
        assert collector.current_size == 0
        assert collector.original_size == byte_size(chunk) + 15
      end

      test "#{coding}: a body under the ceiling is collected decoded" do
        plain = String.duplicate("collect me ", 1_000)
        {:ok, chunk} = Compression.compress(plain, unquote(coding), unquote(opts))

        collector =
          StreamingBodyCollector.start_collection("rec-2", content_encoding: unquote(coding))

        assert {:ok, collector} = StreamingBodyCollector.add_chunk(collector, chunk)
        assert IO.iodata_to_binary(collector.buffer) == plain
      end
    end
  end
end
