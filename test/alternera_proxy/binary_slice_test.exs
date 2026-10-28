defmodule AlterneraProxy.BinarySliceTest do
  @moduledoc """
  The point of these helpers is what `byte_size/1` does NOT tell you: a
  sub-binary is small but keeps every byte of its parent allocated. The
  assertions are therefore on `:binary.referenced_byte_size/1`, not on length.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.BinarySlice

  # Comfortably over the 64-byte heap-binary limit, so slices of it are real
  # sub-binaries rather than copies ERTS makes anyway.
  defp parent, do: :binary.copy("abcdefgh", 128 * 1024)

  describe "truncate/2" do
    test "cuts to the limit without referencing the rest" do
      big = parent()
      slice = BinarySlice.truncate(big, 1024)

      assert byte_size(slice) == 1024
      assert binary_part(big, 0, 1024) == slice
      assert BinarySlice.pinned_bytes(slice) == 0
    end

    test "the plain binary_part/3 it replaces does pin the parent" do
      big = parent()
      shared = binary_part(big, 0, 1024)

      assert byte_size(shared) == 1024
      assert :binary.referenced_byte_size(shared) == byte_size(big)
    end

    test "returns a short binary unchanged" do
      assert BinarySlice.truncate("short", 1024) == "short"
    end

    test "detaches a short binary that is itself a slice of something larger" do
      # A small body carved out of a big read buffer: under the limit, so not
      # cut, but still pinning the buffer if handed on as-is.
      sliver = binary_part(parent(), 0, 512)
      assert :binary.referenced_byte_size(sliver) > 512

      kept = BinarySlice.truncate(sliver, 1024)

      assert kept == sliver
      assert BinarySlice.pinned_bytes(kept) == 0
    end

    test "a limit of zero yields an empty binary" do
      assert BinarySlice.truncate(parent(), 0) == ""
    end
  end

  describe "detach/1" do
    test "copies a sub-binary and leaves an owned binary alone" do
      big = parent()
      shared = binary_part(big, 0, 4096)

      detached = BinarySlice.detach(shared)
      assert detached == shared
      assert BinarySlice.pinned_bytes(detached) == 0

      owned = :binary.copy("x", 4096)
      assert BinarySlice.detach(owned) === owned
    end
  end

  describe "sharing survives the hop into ETS" do
    # This is what makes the defect expensive rather than academic: parking a
    # row in a buffer table does not flatten its sub-binaries. Asserted on the
    # term read BACK out of the table, which is deterministic — unlike
    # `:erlang.memory(:binary)`, which is node-wide and cannot be read
    # reliably from an async test.
    test "a sub-binary in a table still references the whole parent" do
      table = :ets.new(:slice_probe, [:public])
      big = parent()

      :ets.insert(table, {:shared, binary_part(big, 0, 1024)})
      :ets.insert(table, {:detached, BinarySlice.truncate(big, 1024)})

      assert [{:shared, shared}] = :ets.lookup(table, :shared)
      assert [{:detached, detached}] = :ets.lookup(table, :detached)

      assert :binary.referenced_byte_size(shared) == byte_size(big)
      assert BinarySlice.pinned_bytes(detached) == 0
      assert shared == detached
    end
  end
end
