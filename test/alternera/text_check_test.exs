defmodule Alternera.TextCheckTest do
  use ExUnit.Case, async: true

  alias Alternera.TextCheck

  # The module promises the answers of `String.printable?/1` and
  # `String.valid?/1`, so those are what every test compares with.
  defp same?(binary) do
    TextCheck.printable?(binary) == String.printable?(binary) and
      TextCheck.utf8?(binary) == String.valid?(binary)
  end

  defp assert_same(binary) do
    assert same?(binary),
           "another answer than String's for #{inspect(binary, limit: 80, binaries: :as_binaries)}"
  end

  test "agrees for every Unicode character, first and after a wide read" do
    differing =
      for char <- 0..0x10FFFF,
          char not in 0xD800..0xDFFF,
          not (same?(<<char::utf8>>) and same?(<<"abcdefgh", char::utf8>>)),
          do: char

    assert differing == []
  end

  test "agrees for every byte at every position, wide and narrow" do
    # "ååååå" spends the budget of so short a text, so the rest is read by
    # the standard functions.
    for lead <- ["", "å", "ååååå"], position <- 0..80, byte <- 0..255 do
      assert_same(
        lead <>
          String.duplicate("a", position) <> <<byte>> <> String.duplicate("b", 80 - position)
      )
    end
  end

  test "agrees for surrogates and overlong forms, which are not UTF-8" do
    for bytes <- [
          <<0xED, 0xA0, 0x80>>,
          <<0xC0, 0x80>>,
          <<0xF4, 0x90, 0x80, 0x80>>,
          <<0xE2, 0x82>>
        ] do
      refute TextCheck.utf8?(bytes)
      assert_same(bytes)
      assert_same("abcdefghijklmnop" <> bytes <> "abcdefghijklmnop")
    end
  end

  test "agrees for text cut inside a character" do
    text = String.duplicate("aaaaaaråksmörgås €uro 😀 end ", 6)
    for size <- 0..byte_size(text), do: assert_same(binary_part(text, 0, size))
  end

  test "agrees for random bytes and random text" do
    :rand.seed(:exsss, {1, 2, 3})

    for _ <- 1..2_000 do
      assert_same(:rand.bytes(:rand.uniform(24)))

      assert_same(
        for _ <- 1..:rand.uniform(120), into: "", do: <<Enum.random(0x07..0x17F)::utf8>>
      )
    end
  end

  test "reads a large ASCII body several bytes at a time" do
    body = String.duplicate(~s({"id":12345,"name":"abcdefgh"},), 2_000)

    for check <- [&TextCheck.printable?/1, &TextCheck.utf8?/1] do
      {:reductions, before} = Process.info(self(), :reductions)
      assert check.(body)
      {:reductions, later} = Process.info(self(), :reductions)

      assert later - before < byte_size(body) / 4
    end
  end
end
