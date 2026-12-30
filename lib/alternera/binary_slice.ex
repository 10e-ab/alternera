defmodule Alternera.BinarySlice do
  @moduledoc """
  Truncating slices that do not keep the binary they were cut from alive.

  `binary_part/3` on a refc binary (anything over 64 bytes) returns a
  SUB-BINARY: a small term that points into the original. The slice's
  `byte_size/1` is the cut length, but the whole parent stays allocated for as
  long as the slice is reachable. Copying the slice into an ETS table, into a
  LiveView assign or into another process's mailbox copies the POINTER — the
  parent is kept alive there too, verified against `:ets.insert/2`.

  That is exactly backwards for the recording path, whose truncation sites
  exist *because* bodies are too big to keep: a 64 KiB stored body cut out of a
  50 MiB response pinned the full 50 MiB for as long as the row sat in the
  `:exchange_buffer` table, and a 1 KiB preview pinned it for as long as the
  monitor showed that row.

  Use `truncate/2` wherever the cut value is RETAINED — stored in ETS, put in a
  struct that outlives the call, broadcast, or parked in process state. Do not
  use it for a slice that is inspected and dropped within the same expression
  (a magic-number check, a UTF-8 probe): there the sharing is free and the copy
  is not.

  `IO.iodata_to_binary/1` is NOT a substitute. Handed a bare binary, or a list
  holding a single binary, it returns that binary unchanged — sub-binary and
  all.
  """

  @doc """
  The first `max_bytes` of `bin`, never referencing bytes it does not own.

  Shorter binaries are returned unchanged unless they are themselves a
  sub-binary of something larger, in which case they are detached too.
  """
  @spec truncate(binary(), non_neg_integer()) :: binary()
  def truncate(bin, max_bytes)
      when is_binary(bin) and is_integer(max_bytes) and max_bytes >= 0 do
    if byte_size(bin) > max_bytes do
      # The slice is smaller than the parent by construction, so this always
      # copies — `binary_part/3` alone is what pins.
      :binary.copy(binary_part(bin, 0, max_bytes))
    else
      detach(bin)
    end
  end

  @doc """
  `bin` without the start of a UTF-8 character its last bytes hold, for
  text that was cut at a byte. Returned as it is when it is valid, or not
  text at all.
  """
  @spec whole_characters(binary()) :: binary()
  def whole_characters(bin) when is_binary(bin) do
    if Alternera.TextCheck.utf8?(bin) do
      bin
    else
      Enum.find_value(1..min(3, byte_size(bin)), bin, fn cut ->
        prefix = binary_part(bin, 0, byte_size(bin) - cut)
        if Alternera.TextCheck.utf8?(prefix), do: prefix
      end)
    end
  end

  @doc """
  `bin` with any sharing broken, so retaining it retains nothing else.

  A no-op for a binary that already owns its bytes, which `binary_part/3`
  guarantees for slices under 64 bytes (ERTS copies those onto the heap
  instead of building a sub-binary). Call this when storing a binary that
  arrived from somewhere else and may be a slice of a much larger buffer.
  """
  @spec detach(binary()) :: binary()
  def detach(bin) when is_binary(bin) do
    if :binary.referenced_byte_size(bin) > byte_size(bin) do
      :binary.copy(bin)
    else
      bin
    end
  end

  @doc """
  Bytes kept alive by `bin` beyond its own size. `0` when it shares nothing.

  For assertions in tests and for the load-test sampler; not used on the hot
  path.
  """
  @spec pinned_bytes(binary()) :: non_neg_integer()
  def pinned_bytes(bin) when is_binary(bin) do
    :binary.referenced_byte_size(bin) - byte_size(bin)
  end
end
