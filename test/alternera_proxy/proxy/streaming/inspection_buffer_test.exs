defmodule AlterneraProxy.Proxy.Streaming.InspectionBufferTest do
  @moduledoc """
  Contract tests for AlterneraProxy.Proxy.Streaming.InspectionBuffer.

  See specs/023-streaming-proxy/contracts/inspection-buffer.md and FR-029a..h.

  These tests are written before the module is implemented (TDD red phase) —
  they will fail to compile until the module exists.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.InspectionBuffer

  @buffered_event [:alternera_proxy, :streaming, :body_inspection, :buffered]
  @skipped_event [:alternera_proxy, :streaming, :body_inspection, :skipped]

  # `tenant_id` scopes the (global) handler to this test's own buffer — see
  # `attach_scoped/4`.
  defp attach_telemetry(handler_id, events, tenant_id) do
    test_pid = self()

    :telemetry.attach_many(
      handler_id,
      events,
      fn event, measurements, metadata, _config ->
        if metadata[:tenant_id] == tenant_id do
          send(test_pid, {:telemetry, event, measurements, metadata})
        end
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  # Attach a handler that only forwards events for THIS test's buffer. The
  # handler is global, so a concurrently-running test emitting the same event
  # would otherwise satisfy an `assert_receive` — or trip a `refute_receive` —
  # in a test that never fired it.
  defp attach_scoped(handler_id, event, tenant_id, msg) do
    caller = self()

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, metadata, _config ->
        if metadata[:tenant_id] == tenant_id, do: send(caller, msg)
      end,
      nil
    )

    ExUnit.Callbacks.on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp unique_tenant(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp gzip(bin) do
    z = :zlib.open()
    :zlib.deflateInit(z, :default, :deflated, 16 + 15, 8, :default)
    compressed = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(compressed)
  end

  defp deflate(bin) do
    z = :zlib.open()
    :zlib.deflateInit(z)
    compressed = :zlib.deflate(z, bin, :finish)
    :zlib.deflateEnd(z)
    :zlib.close(z)
    IO.iodata_to_binary(compressed)
  end

  describe "identity encoding under cap" do
    test "single-chunk identity body returns the raw bytes on complete" do
      buf = InspectionBuffer.allocate(1024, :identity, tenant_id: "t1")
      payload = "hello, world"

      assert {:ok, buf} = InspectionBuffer.feed(buf, payload)
      assert {:ok, decoded} = InspectionBuffer.complete(buf)
      assert decoded == payload
    end

    test "multi-chunk identity body is reassembled correctly" do
      buf = InspectionBuffer.allocate(1024, :identity, tenant_id: "t1")

      assert {:ok, buf} = InspectionBuffer.feed(buf, "part-1;")
      assert {:ok, buf} = InspectionBuffer.feed(buf, "part-2;")
      assert {:ok, buf} = InspectionBuffer.feed(buf, "part-3")

      assert {:ok, "part-1;part-2;part-3"} = InspectionBuffer.complete(buf)
    end
  end

  describe "compressed encodings under cap" do
    test "gzip body within cap decompresses to plaintext" do
      plain = "the quick brown fox jumps over the lazy dog"
      compressed = gzip(plain)

      buf = InspectionBuffer.allocate(1024, :gzip, tenant_id: "t1")
      assert {:ok, buf} = InspectionBuffer.feed(buf, compressed)
      assert {:ok, ^plain} = InspectionBuffer.complete(buf)
    end

    test "deflate body within cap decompresses to plaintext" do
      plain = "another payload for the inspection buffer"
      compressed = deflate(plain)

      buf = InspectionBuffer.allocate(1024, :deflate, tenant_id: "t1")
      assert {:ok, buf} = InspectionBuffer.feed(buf, compressed)
      assert {:ok, ^plain} = InspectionBuffer.complete(buf)
    end

    @tag :brotli
    test "brotli body within cap decompresses to plaintext" do
      # Skip if no brotli decompressor is wired in. Implementation may use
      # a NIF (e.g. :brotli) or any other supporting library.
      if Code.ensure_loaded?(:brotli) do
        plain = "brotli payload"
        {:ok, compressed} = :brotli.encode(plain)
        compressed = IO.iodata_to_binary(compressed)
        buf = InspectionBuffer.allocate(1024, :br, tenant_id: "t1")
        assert {:ok, buf} = InspectionBuffer.feed(buf, compressed)
        assert {:ok, ^plain} = InspectionBuffer.complete(buf)
      else
        # brotli decompressor not available; test pending wiring
        :ok
      end
    end

    @tag :zstd
    test "zstd body within cap decompresses to plaintext" do
      if Code.ensure_loaded?(:ezstd) or Code.ensure_loaded?(:zstd) do
        plain = "zstd payload"

        compressed =
          if Code.ensure_loaded?(:ezstd), do: :ezstd.compress(plain), else: :zstd.compress(plain)

        buf = InspectionBuffer.allocate(1024, :zstd, tenant_id: "t1")
        assert {:ok, buf} = InspectionBuffer.feed(buf, compressed)
        assert {:ok, ^plain} = InspectionBuffer.complete(buf)
      else
        # zstd decompressor not available; test pending wiring
        :ok
      end
    end
  end

  describe "over-cap behavior" do
    test "decoded size exceeds cap mid-stream → {:over_cap, _}, subsequent feeds no-op, complete skips" do
      buf = InspectionBuffer.allocate(10, :identity, tenant_id: "t1")

      assert {:ok, buf} = InspectionBuffer.feed(buf, "12345")
      # This second chunk pushes decoded size over the cap of 10.
      assert {:over_cap, buf} = InspectionBuffer.feed(buf, "6789ABCDEF")

      # Subsequent feeds must remain :over_cap (no-ops).
      assert {:over_cap, buf} = InspectionBuffer.feed(buf, "more")
      assert {:over_cap, buf} = InspectionBuffer.feed(buf, "")

      assert {:skip, :over_cap} = InspectionBuffer.complete(buf)
    end

    test "compressed body whose wire size ≤ cap but decoded > cap is still :over_cap" do
      # Generate a highly compressible plaintext that decompresses to a
      # large payload while the wire (compressed) bytes stay small.
      plain = String.duplicate("A", 10_000)
      compressed = gzip(plain)
      assert byte_size(compressed) < 200

      buf = InspectionBuffer.allocate(500, :gzip, tenant_id: "t1")

      # Either the feed or the complete must surface the over-cap condition
      # (depending on whether the implementation streams decompression
      # incrementally or buffers wire bytes first). Accept both shapes.
      result = InspectionBuffer.feed(buf, compressed)

      case result do
        {:over_cap, buf} ->
          assert {:skip, :over_cap} = InspectionBuffer.complete(buf)

        {:ok, buf} ->
          assert {:skip, :over_cap} = InspectionBuffer.complete(buf)
      end
    end

    test "gzip bomb fed as ONE whole-body chunk trips :over_cap (wire-sliced, bounded)" do
      # W5.1: a compressed body whose WIRE size fits under the cap but inflates
      # ~1000:1, fed as a single chunk (the H1 prebuffer path). do_feed slices
      # the wire input at 16 KiB and re-checks the cap between slices, so it
      # trips :over_cap after ~one slice's inflation and stops — the remaining
      # wire bytes are never decompressed. (Before the fix, the whole bomb was
      # inflated in one :zlib.inflate before the cap check.)
      plain = String.duplicate("A", 64 * 1024 * 1024)
      compressed = gzip(plain)
      assert byte_size(compressed) < 100 * 1024

      buf = InspectionBuffer.allocate(1024 * 1024, :gzip, tenant_id: "t1")

      # Must terminate promptly with a skip rather than hang/OOM inflating 64 MiB.
      result = InspectionBuffer.feed(buf, compressed)
      assert match?({:over_cap, _}, result)
      assert {:skip, :over_cap} = InspectionBuffer.complete(elem(result, 1))
    end

    for {encoding, coding, opts} <- [{:br, "br", [brotli_quality: 5]}, {:zstd, "zstd", []}] do
      test "#{encoding}: one small chunk that inflates far past the cap trips :over_cap" do
        # Smaller than one wire slice, so slicing does not bound it: the
        # decoder is told the room left under the cap and stops there.
        {:ok, compressed} =
          AlterneraProxy.Compression.compress(
            :binary.copy(<<0>>, 32 * 1024 * 1024),
            unquote(coding),
            unquote(opts)
          )

        assert byte_size(compressed) < 16 * 1024

        buf = InspectionBuffer.allocate(1024 * 1024, unquote(encoding), tenant_id: "t1")

        assert {:over_cap, buf} = InspectionBuffer.feed(buf, compressed)
        assert {:skip, :over_cap} = InspectionBuffer.complete(buf)
      end

      test "#{encoding}: a body under the cap decodes whole" do
        plain = String.duplicate("inspect me ", 20_000)

        {:ok, compressed} =
          AlterneraProxy.Compression.compress(plain, unquote(coding), unquote(opts))

        buf = InspectionBuffer.allocate(1024 * 1024, unquote(encoding), tenant_id: "t1")

        assert {:ok, buf} = InspectionBuffer.feed(buf, compressed)
        assert {:ok, ^plain} = InspectionBuffer.complete(buf)
      end
    end
  end

  describe "unsupported encoding" do
    test "Content-Encoding the buffer can't decode → :encoding_unsupported, complete skips" do
      buf = InspectionBuffer.allocate(1024, :compress, tenant_id: "t1")

      # The unsupported state may be surfaced at allocate or first feed.
      result = InspectionBuffer.feed(buf, "anything")

      case result do
        {:encoding_unsupported, buf} ->
          assert {:skip, :encoding_unsupported} = InspectionBuffer.complete(buf)

        other ->
          flunk("expected {:encoding_unsupported, _}, got #{inspect(other)}")
      end
    end
  end

  describe "over-time behavior" do
    test "exceeding configured timeout_ms yields {:over_time, _} and complete skips" do
      buf =
        InspectionBuffer.allocate(1024, :identity,
          tenant_id: "t1",
          timeout_ms: 50
        )

      :timer.sleep(100)

      assert {:over_time, buf} = InspectionBuffer.feed(buf, "tardy")
      assert {:skip, :over_time} = InspectionBuffer.complete(buf)
    end
  end

  describe "telemetry: [:body_inspection, :buffered]" do
    test "fires once on :complete with measurements + tenant_id, encoding metadata" do
      tenant_id = unique_tenant("tenant-A")

      attach_telemetry(
        "inspection-buffer-buffered-#{System.unique_integer([:positive])}",
        [@buffered_event],
        tenant_id
      )

      buf = InspectionBuffer.allocate(1024, :identity, tenant_id: tenant_id)
      {:ok, buf} = InspectionBuffer.feed(buf, "hello")
      assert {:ok, "hello"} = InspectionBuffer.complete(buf)

      assert_receive {:telemetry, @buffered_event, measurements, metadata}, 200
      assert is_integer(measurements.decoded_size)
      assert is_integer(measurements.wire_size)
      assert is_integer(measurements.decompression_ns)
      assert is_integer(measurements.total_buffer_ns)
      assert metadata.tenant_id == tenant_id
      assert metadata.encoding == :identity

      refute_receive {:telemetry, @buffered_event, _, _}, 50
    end
  end

  describe "telemetry: [:body_inspection, :skipped]" do
    test "fires once on terminal skip with reason, cap_bytes, encoding metadata" do
      tenant_id = unique_tenant("tenant-B")

      attach_telemetry(
        "inspection-buffer-skipped-#{System.unique_integer([:positive])}",
        [@skipped_event],
        tenant_id
      )

      buf = InspectionBuffer.allocate(8, :identity, tenant_id: tenant_id)
      _ = InspectionBuffer.feed(buf, "this-is-far-longer-than-cap")

      # Some implementations emit the skipped event at the over-cap transition;
      # others at complete/release. Cover the most flexible case: complete must
      # produce a skip terminal.
      buf =
        case InspectionBuffer.feed(buf, "and-more") do
          {:over_cap, b} -> b
          {:ok, b} -> b
          other -> flunk("unexpected: #{inspect(other)}")
        end

      assert {:skip, :over_cap} = InspectionBuffer.complete(buf)

      assert_receive {:telemetry, @skipped_event, measurements, metadata}, 200
      assert is_integer(measurements.decoded_size_at_skip)
      assert is_integer(measurements.wire_size_at_skip)
      assert metadata.tenant_id == tenant_id
      assert metadata.reason == :over_cap
      assert metadata.cap_bytes == 8
      assert metadata.encoding == :identity
    end
  end

  describe "complete/1 telemetry idempotency" do
    test "second complete/1 call does NOT re-fire :buffered telemetry" do
      handler_id = "ib-idempotent-#{System.unique_integer([:positive])}"
      tenant_id = unique_tenant("ib-idempotent")

      :ok = attach_scoped(handler_id, @buffered_event, tenant_id, :buffered)

      buf = InspectionBuffer.allocate(1024, :identity, tenant_id: tenant_id)
      {:ok, buf} = InspectionBuffer.feed(buf, "abc")

      assert {:ok, "abc"} = InspectionBuffer.complete(buf)
      assert_receive :buffered, 200

      # Re-complete on the same atomics flag must NOT re-fire.
      assert {:ok, "abc"} = InspectionBuffer.complete(%{buf | state: :complete})
      refute_receive :buffered, 100
    end

    test "second complete/1 call on over_cap buffer does NOT re-fire :skipped" do
      handler_id = "ib-idempotent-skip-#{System.unique_integer([:positive])}"
      tenant_id = unique_tenant("ib-idempotent-skip")

      :ok = attach_scoped(handler_id, @skipped_event, tenant_id, :skipped)

      buf = InspectionBuffer.allocate(4, :identity, tenant_id: tenant_id)
      {:over_cap, buf} = InspectionBuffer.feed(buf, "abcdefgh")

      assert {:skip, :over_cap} = InspectionBuffer.complete(buf)
      assert_receive :skipped, 200

      assert {:skip, :over_cap} = InspectionBuffer.complete(buf)
      refute_receive :skipped, 100
    end
  end

  describe "release/1" do
    test "release returns :ok and the buffer is no longer feedable" do
      buf = InspectionBuffer.allocate(1024, :identity, tenant_id: "t1")
      {:ok, buf} = InspectionBuffer.feed(buf, "abc")

      assert :ok = InspectionBuffer.release(buf)

      # After release, further feeds must not return a healthy {:ok, _}.
      # Implementations may raise or return an error tuple; both are
      # conservatively acceptable.
      result =
        try do
          InspectionBuffer.feed(buf, "xyz")
        rescue
          _ -> :raised
        catch
          _, _ -> :caught
        end

      refute match?({:ok, _}, result),
             "expected released buffer to not accept feeds, got #{inspect(result)}"
    end
  end
end
