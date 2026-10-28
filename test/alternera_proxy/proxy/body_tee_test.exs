defmodule AlterneraProxy.Proxy.BodyTeeTest do
  # async: false because the setup below overrides the global :storage_paths
  # Application config. Body readers resolve paths against the CURRENT config,
  # so a concurrent test that stored a body under the real root sees its file
  # refused while this swap is in effect (same reason
  # contract/websocket_file_storage_test.exs is sync).
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.BodyTee

  @threshold 1024

  setup do
    # Use a per-test scratch dir so spilled files don't collide between tests
    # and so cleanup is straightforward.
    scratch = Path.join(System.tmp_dir!(), "body_tee_test_#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(scratch)

    prev = Application.get_env(:alternera_proxy, :storage_paths, [])

    # Keyword.put, not a fresh list: replacing the whole list drops every other
    # storage path (ssl_certs_dir, ca_cert_file, ...) for the duration.
    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :storage_paths, prev)
      _ = File.rm_rf(scratch)
    end)

    {:ok, scratch: scratch}
  end

  describe "init/1" do
    test "discard mode requires no other options" do
      tee = BodyTee.init(on_overflow: :discard)
      assert tee.mode == :discard
      assert tee.threshold == 0
    end

    test "spill_to_file/truncate default threshold is BodyStorage.inline_threshold/0" do
      expected = AlterneraProxy.BodyStorage.inline_threshold()
      tee = BodyTee.init(on_overflow: :truncate)
      assert tee.threshold == expected
      assert tee.mode == :memory
    end

    test "explicit threshold overrides default" do
      tee = BodyTee.init(on_overflow: :truncate, threshold: 42)
      assert tee.threshold == 42
    end

    test "raises if on_overflow missing" do
      assert_raise KeyError, fn -> BodyTee.init([]) end
    end
  end

  describe "memory-only path (below threshold)" do
    test "captures bytes in iodata accumulator", _ctx do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: @threshold)
        |> BodyTee.capture("hello ")
        |> BodyTee.capture("world")

      assert {:inline, "hello world", 11, false} = BodyTee.finalize(tee)
    end

    test "empty captures are no-ops", _ctx do
      tee = BodyTee.init(on_overflow: :truncate, threshold: @threshold)
      tee = BodyTee.capture(tee, <<>>)
      tee = BodyTee.capture(tee, "")
      assert {:inline, "", 0, false} = BodyTee.finalize(tee)
    end

    test "iodata input is normalized to binary" do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: @threshold)
        |> BodyTee.capture(["a", ["b", "c"], "d"])

      assert {:inline, "abcd", 4, false} = BodyTee.finalize(tee)
    end
  end

  describe "truncate overflow" do
    test "stops appending past threshold but keeps total_size honest" do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: 10)
        |> BodyTee.capture(String.duplicate("a", 8))
        |> BodyTee.capture(String.duplicate("b", 20))

      # First chunk fits (8 bytes). Second chunk: 2 bytes fill the buffer to
      # the 10-byte cap, the remaining 18 bytes are dropped from the
      # recording but counted in total_size.
      assert {:inline, body, 28, true} = BodyTee.finalize(tee)
      assert body == "aaaaaaaabb"
    end

    test "single oversized chunk truncates cleanly" do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: 5)
        |> BodyTee.capture("0123456789")

      assert {:inline, "01234", 10, true} = BodyTee.finalize(tee)
    end

    test "subsequent captures after truncation only update total_size" do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: 4)
        |> BodyTee.capture("aaaa")
        |> BodyTee.capture("bb")
        |> BodyTee.capture("ccc")

      assert {:inline, "aaaa", 9, true} = BodyTee.finalize(tee)
    end
  end

  # What the accumulator keeps must not hold a larger binary alive: a 64 KiB
  # slice of a 16 MiB inflate output pinned all of it until the message
  # ended. (Slices of 64 bytes or less are copies already, so the sizes here
  # are larger.)
  describe "what the accumulator holds" do
    test "a prefix cut from a large chunk does not keep the chunk" do
      big = :binary.copy("x", 1_000_000)

      tee = BodyTee.init(on_overflow: :truncate, threshold: 4_096) |> BodyTee.capture(big)

      assert held_bytes(tee) == 4_096
    end

    test "a chunk that is itself a slice of a larger binary is copied" do
      read = :binary.copy("y", 1_000_000)
      slice = binary_part(read, 0, 1_000)

      tee = BodyTee.init(on_overflow: :truncate, threshold: 4_096) |> BodyTee.capture(slice)

      assert held_bytes(tee) == 1_000
    end

    test "iodata past the threshold of a truncated tee is only counted" do
      tee =
        BodyTee.init(on_overflow: :truncate, threshold: 4)
        |> BodyTee.capture("aaaa")
        |> BodyTee.capture(["bb", ["ccc"]])

      assert {:inline, "aaaa", 9, true} = BodyTee.finalize(tee)
    end
  end

  # Bytes the accumulator keeps referenced, counting whole referenced binaries.
  defp held_bytes(tee) do
    tee.acc |> List.flatten() |> Enum.map(&:binary.referenced_byte_size/1) |> Enum.sum()
  end

  describe "spill_to_file overflow" do
    test "spills to a file once threshold is exceeded; file contains all bytes",
         %{scratch: _scratch} do
      tee =
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: 10,
          tenant_id: nil,
          record_id: "rec-#{:rand.uniform(1_000_000)}",
          url: "https://example.com/upload",
          content_type: "application/octet-stream"
        )
        |> BodyTee.capture(String.duplicate("a", 8))
        # Crosses threshold mid-chunk
        |> BodyTee.capture(String.duplicate("b", 20))

      assert {:file, path, 28} = BodyTee.finalize(tee)
      assert File.exists?(path)
      assert File.read!(path) == String.duplicate("a", 8) <> String.duplicate("b", 20)
    end

    test "subsequent chunks after spill go to file, not memory" do
      tee =
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: 5,
          tenant_id: nil,
          record_id: "rec-#{:rand.uniform(1_000_000)}",
          url: "https://example.com/big",
          content_type: "text/plain"
        )
        |> BodyTee.capture("aaaaa")
        |> BodyTee.capture("bbbbb")
        |> BodyTee.capture("ccccc")

      assert {:file, path, 15} = BodyTee.finalize(tee)
      assert File.read!(path) == "aaaaabbbbbccccc"
    end

    test "mid-stream write failure removes partial file and reports capture failure" do
      tee =
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: 5,
          tenant_id: nil,
          record_id: "rec-#{:rand.uniform(1_000_000)}",
          url: "https://example.com/broken",
          content_type: "text/plain"
        )
        |> BodyTee.capture("aaaaa")
        |> BodyTee.capture("bbbbb")

      # In file mode with 10 bytes on disk. Close the fd out from under the
      # tee so the next IO.binwrite deterministically fails.
      assert tee.mode == :file
      path = tee.file_path
      assert File.exists?(path)
      :ok = File.close(tee.fd)

      # (test env runs with `config :logger, level: :none`, so we assert
      # on tee state rather than on the emitted error log)
      tee = BodyTee.capture(tee, "ccccc")

      # The partial file is gone — no orphan on disk, no dangling path.
      refute File.exists?(path)
      assert tee.file_path == nil
      assert tee.capture_failed?

      # Subsequent bytes are discarded but still counted.
      tee = BodyTee.capture(tee, "ddddd")
      assert {:capture_failed, 20} = BodyTee.finalize(tee)
    end

    test "to_recording_result/2 shapes capture failure as an explicit capture_failed marker (L1.5)" do
      tee =
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: 4,
          tenant_id: nil,
          record_id: "rec-#{:rand.uniform(1_000_000)}",
          url: "https://example.com/broken2",
          content_type: "text/plain"
        )
        |> BodyTee.capture("aaaabbbb")

      assert tee.mode == :file
      :ok = File.close(tee.fd)

      tee = BodyTee.capture(tee, "cccc")
      result = BodyTee.to_recording_result(tee, %{"Content-Type" => "text/plain"})

      # Empty body + a pre-baked :capture_failed storage map: no content,
      # honest size, and an explicit marker so the lost body is
      # distinguishable in the DB from a genuinely empty one
      # (docs/WS_RECORDER_DROP_RETHINK.md L1.5). Crucially NOT
      # {:ok, %{content: <<>>, storage_type: :inline_text, ...}} which would
      # claim an empty prefix was captured.
      assert {<<>>, 12, {:ok, storage}, "text/plain"} = result
      assert storage.storage_type == :capture_failed
      assert storage.content == nil
      assert storage.file_path == nil
      assert storage.size == 12
      assert storage.is_truncated
    end

    test "discard/1 closes file and removes it" do
      tee =
        BodyTee.init(
          on_overflow: :spill_to_file,
          threshold: 3,
          tenant_id: nil,
          record_id: "rec-#{:rand.uniform(1_000_000)}",
          url: "https://example.com/abort",
          content_type: "text/plain"
        )
        |> BodyTee.capture("aaaa")

      path = tee.file_path
      assert File.exists?(path)
      assert :ok = BodyTee.discard(tee)
      refute File.exists?(path)
    end
  end

  describe "discard mode" do
    test "captures nothing but still tracks total_size" do
      tee =
        BodyTee.init(on_overflow: :discard)
        |> BodyTee.capture("hello")
        |> BodyTee.capture(String.duplicate("x", 1_000_000))

      assert {:discarded, 1_000_005} = BodyTee.finalize(tee)
    end
  end

  describe ":max_size" do
    defp spilling(max_size) do
      BodyTee.init(
        on_overflow: :spill_to_file,
        threshold: @threshold,
        max_size: max_size,
        tenant_id: nil,
        record_id: "cap-#{:erlang.unique_integer([:positive])}",
        url: "http://example.test/big",
        content_type: "text/plain"
      )
    end

    test "a spilled file stops growing at the cap and finalizes truncated" do
      body = :binary.copy("x", 5_000)
      tee = spilling(3_000) |> BodyTee.capture(binary_part(body, 0, 2_000))
      assert tee.mode == :file

      tee = tee |> BodyTee.capture(binary_part(body, 2_000, 2_000)) |> BodyTee.capture("tail")
      assert tee.mode == :capped

      assert {:file_truncated, path, 4_004} = BodyTee.finalize(tee)
      assert File.read!(path) == binary_part(body, 0, 3_000)
    end

    test "a body exactly at the cap is complete" do
      tee = spilling(3_000) |> BodyTee.capture(:binary.copy("x", 3_000))

      assert tee.mode == :file
      assert {:file, path, 3_000} = BodyTee.finalize(tee)
      assert File.stat!(path).size == 3_000
    end

    test "a failed write of the bytes that reach the cap is a capture failure" do
      tee = spilling(3_000) |> BodyTee.capture(:binary.copy("x", 2_000))
      assert tee.mode == :file
      path = tee.file_path

      # The fd closed under the tee: the partial write at the cap fails, as a
      # failed overflow-suffix write does (both go through the file path).
      :ok = File.close(tee.fd)
      tee = BodyTee.capture(tee, :binary.copy("y", 2_000))

      assert tee.capture_failed?
      refute File.exists?(path)
      assert {:capture_failed, 4_000} = BodyTee.finalize(tee)
    end

    test "a cap crossed by the chunk that overflows the threshold applies at once" do
      tee = spilling(1_500) |> BodyTee.capture(:binary.copy("y", 4_000))

      assert tee.mode == :capped
      assert {:file_truncated, path, 4_000} = BodyTee.finalize(tee)
      assert File.stat!(path).size == 1_500
    end

    test "the recording result marks a capped file truncated with the whole size" do
      tee = spilling(1_500) |> BodyTee.capture(:binary.copy("y", 4_000))

      assert {<<>>, 4_000, {:ok, storage}, "text/plain"} =
               BodyTee.to_recording_result(tee, %{"content-type" => "text/plain"})

      assert %{storage_type: :file, is_truncated: true, size: 4_000} = storage
    end

    test "a cap at or below the threshold truncates in memory" do
      tee = spilling(100) |> BodyTee.capture(:binary.copy("z", 4_000))

      assert tee.mode == :memory
      assert {:inline, kept, 4_000, true} = BodyTee.finalize(tee)
      assert byte_size(kept) == 100
    end

    test "nil and 0 are no cap" do
      for cap <- [nil, 0] do
        tee = spilling(cap) |> BodyTee.capture(:binary.copy("x", 4_000))
        assert {:file, path, 4_000} = BodyTee.finalize(tee)
        assert File.stat!(path).size == 4_000
      end
    end

    test "discard removes a capped file" do
      tee = spilling(1_500) |> BodyTee.capture(:binary.copy("y", 4_000))
      path = tee.file_path
      assert File.exists?(path)
      assert :ok = BodyTee.discard(tee)
      refute File.exists?(path)
    end
  end
end
