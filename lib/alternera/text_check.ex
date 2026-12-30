defmodule Alternera.TextCheck do
  @moduledoc """
  Whether a whole body is text: `String.printable?/1` and `String.valid?/1`
  with the same answer for every binary, several bytes at a time where the
  text is ASCII.

  The recorder asks one of the two of every body up to the inline threshold
  (64 KiB), and the standard functions make one or two calls per character:
  197,000 reductions to find a 64 KiB JSON body printable, against about
  8,000 here. Measured 2026-12-30 on a 4-core Linux machine with a production
  build, that was the largest single cost of recording a 256 KB response.

  The wide read fails at a character outside ASCII, so text full of them
  would cost about twice what the standard functions take (which is what
  `String.valid?(body, :fast_ascii)` does). Each such character therefore
  counts against a budget of one per `@bytes_per_other` bytes of the body, and
  when it is spent the standard function reads the rest. JSON with accented
  names stays on the wide read; Swedish or Chinese prose soon leaves it.
  """

  import Bitwise

  @bytes_per_other 24

  # The characters nearly all printable text is made of.
  defguardp common(byte) when byte in 0x20..0x7E or byte in [?\n, ?\r, ?\t]

  @doc "The answer of `String.printable?/1`: UTF-8, and only printable characters."
  @spec printable?(binary()) :: boolean()
  def printable?(binary) when is_binary(binary), do: printable?(binary, budget(binary))

  defp printable?(<<a, b, c, d, e, f, g, h, rest::binary>>, budget)
       when common(a) and common(b) and common(c) and common(d) and
              common(e) and common(f) and common(g) and common(h),
       do: printable?(rest, budget)

  defp printable?(<<byte, rest::binary>>, budget) when common(byte), do: printable?(rest, budget)
  defp printable?(<<>>, _budget), do: true
  defp printable?(rest, 0), do: String.printable?(rest)

  defp printable?(<<char::utf8, rest::binary>>, budget)
       when char in 0xA0..0xD7FF or char in 0xE000..0xFFFD or char in 0x10000..0x10FFFF or
              char in [?\v, ?\b, ?\f, ?\e, ?\d, ?\a],
       do: printable?(rest, budget - 1)

  defp printable?(_binary, _budget), do: false

  @doc "The answer of `String.valid?/1`: whether the bytes are UTF-8."
  @spec utf8?(binary()) :: boolean()
  def utf8?(binary) when is_binary(binary), do: utf8?(binary, budget(binary))

  # Seven bytes are the widest integer that is not a bignum; all are ASCII
  # when none has its high bit set.
  defp utf8?(<<bytes::56, rest::binary>>, budget) when band(bytes, 0x80808080808080) == 0,
    do: utf8?(rest, budget)

  defp utf8?(<<byte, rest::binary>>, budget) when byte < 0x80, do: utf8?(rest, budget)
  defp utf8?(<<>>, _budget), do: true
  defp utf8?(rest, 0), do: String.valid?(rest)
  defp utf8?(<<_::utf8, rest::binary>>, budget), do: utf8?(rest, budget - 1)
  defp utf8?(_binary, _budget), do: false

  defp budget(binary), do: div(byte_size(binary), @bytes_per_other)
end
