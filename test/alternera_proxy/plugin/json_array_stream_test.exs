defmodule AlterneraProxy.Plugin.JsonArrayStreamTest do
  @moduledoc """
  `JsonArrayStream` splits a top-level JSON array arriving in pieces into
  its elements' text, however the pieces are cut; a body that is not an
  array is told apart before anything of it is consumed.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Plugin.JsonArrayStream, as: ArrayStream

  # Feeds `pieces` and returns the elements, or the first non-ok answer.
  defp run(pieces) do
    Enum.reduce_while(pieces, {:fed, [], ArrayStream.new()}, fn piece, {:fed, acc, st} ->
      case ArrayStream.feed(st, piece) do
        {:ok, elements, st} -> {:cont, {:fed, acc ++ elements, st}}
        other -> {:halt, other}
      end
    end)
    |> case do
      {:fed, elements, st} ->
        case ArrayStream.finish(st) do
          :ok -> {:ok, elements}
          other -> other
        end

      other ->
        other
    end
  end

  defp cuts(text) do
    n = byte_size(text)

    for i <- 0..n, j <- i..n do
      [binary_part(text, 0, i), binary_part(text, i, j - i), binary_part(text, j, n - j)]
    end
  end

  test "splits elements, nested values and strings with brackets and escapes in them" do
    text = ~s( [ {"a":[1,{"b":"]}"}]} , "x\\"]", 3 ,[ ] , null ] )

    for pieces <- cuts(text) do
      assert run(pieces) ==
               {:ok, [~s({"a":[1,{"b":"]}"}]}), ~s("x\\"]"), "3", "[ ]", "null"]},
             inspect(pieces)
    end
  end

  test "an empty array has no elements" do
    assert run(["[", " ", "]"]) == {:ok, []}
  end

  test "a body that is not an array is told apart at its first byte" do
    # Everything fed so far comes back, for the caller to send on as it is.
    assert {:not_array, " \n{\"a\":1}"} = ArrayStream.feed(ArrayStream.new(), " \n{\"a\":1}")

    {:ok, [], st} = ArrayStream.feed(ArrayStream.new(), "  ")
    assert {:not_array, "  \"s\""} = ArrayStream.feed(st, "\"s\"")
  end

  test "an empty or blank body is not an array either" do
    assert ArrayStream.finish(ArrayStream.new()) == :not_array
    {:ok, [], st} = ArrayStream.feed(ArrayStream.new(), "  ")
    assert ArrayStream.finish(st) == :not_array
  end

  # An element's own text is the decoder's to judge (`[1 2]` is one
  # element, `1 2`, that does not decode); the scanner judges the array.
  test "broken arrays are errors" do
    assert {:error, _} = run(["[1,]"])
    assert {:error, _} = run(["[,1]"])
    assert {:error, _} = run(["[1]x"])
    assert {:error, _} = run(["[1"])
    assert {:error, _} = run(["[\"open"])
    # Caught at once, not buffered until the body ends.
    assert {:error, :bad_nesting} = ArrayStream.feed(ArrayStream.new(), "[1}")
  end

  test "an element, or the whitespace before the array, over the cap is refused" do
    small = ArrayStream.new(max_element_bytes: 8)

    assert {:ok, ["12345678"], _st} = ArrayStream.feed(small, "[12345678]")
    assert {:error, :element_too_large} = ArrayStream.feed(small, "[123456789]")

    # Across pieces, before the element completes.
    {:ok, [], st} = ArrayStream.feed(small, ~s(["abcd))
    assert {:error, :element_too_large} = ArrayStream.feed(st, "efgh")

    {:ok, [], st} = ArrayStream.feed(small, "     ")
    assert {:error, :element_too_large} = ArrayStream.feed(st, "    ")

    # The count starts over for each element.
    assert {:ok, ["1234567", "1234567"], _st} = ArrayStream.feed(small, "[1234567,1234567]")
  end

  property "elements decode to what the whole array decodes to" do
    check all(
            values <-
              list_of(
                one_of([
                  integer(),
                  float(),
                  string(:printable, max_length: 6),
                  constant(nil),
                  list_of(integer(), max_length: 3),
                  map_of(string(:alphanumeric, max_length: 3), integer(), max_length: 3)
                ]),
                max_length: 6
              ),
            cut <- integer(0..200)
          ) do
      text = Jason.encode!(values)
      at = min(cut, byte_size(text))
      pieces = [binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)]

      assert {:ok, elements} = run(pieces)
      assert Enum.map(elements, &Jason.decode!/1) == Jason.decode!(text)
    end
  end

  # The scan carries an element's text, a string and an escape across
  # pieces; pretty-printed whitespace sits around and between elements.
  property "pretty-printed arrays cut into many small pieces split the same" do
    check all(
            values <-
              list_of(
                one_of([
                  string(:printable, max_length: 8),
                  list_of(string(:printable, max_length: 4), max_length: 3),
                  map_of(string(:printable, max_length: 3), string(:printable, max_length: 4),
                    max_length: 3
                  )
                ]),
                max_length: 5
              ),
            sizes <- list_of(integer(1..7), min_length: 1)
          ) do
      text = Jason.encode!(values, pretty: true)

      assert {:ok, elements} = run(pieces(text, Stream.cycle(sizes)))
      assert Enum.map(elements, &Jason.decode!/1) == values
    end
  end

  defp pieces(<<>>, _sizes), do: []

  defp pieces(text, sizes) do
    [size] = Enum.take(sizes, 1)
    size = min(size, byte_size(text))
    <<piece::binary-size(^size), rest::binary>> = text
    [piece | pieces(rest, Stream.drop(sizes, 1))]
  end
end
