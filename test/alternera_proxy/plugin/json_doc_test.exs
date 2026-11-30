defmodule AlterneraProxy.Plugin.JsonDocTest do
  @moduledoc """
  `Plugin.JsonIndex` and `Plugin.JsonDoc` against the decode they stand in
  for: a path read through the index answers what `JsonPath.fetch/2` answers
  on the decoded text, and the index accepts the texts Jason accepts.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Plugin.JsonDoc
  alias AlterneraProxy.Plugin.JsonIndex
  alias AlterneraProxy.Plugin.JsonPath

  @moduletag :tmp_dir

  ## Generated JSON, written with chosen whitespace and key spellings

  # A tree: {:obj, [{raw_key, value}]}, {:arr, [value]} or {:lit, text}.
  defp tree do
    scalar =
      one_of([
        constant({:lit, "null"}),
        constant({:lit, "true"}),
        constant({:lit, "false"}),
        map(integer(), &{:lit, Integer.to_string(&1)}),
        map(float(), &{:lit, Jason.encode!(&1)}),
        constant({:lit, "-0"}),
        constant({:lit, "1.5e3"}),
        map(string(:printable, max_length: 12), &{:lit, Jason.encode!(&1)}),
        map(string(:alphanumeric, min_length: 20, max_length: 200), &{:lit, Jason.encode!(&1)}),
        # Past the 32 bytes `JsonDoc` walks one by one before it skips to
        # the next quote or backslash, escapes included.
        map(string(:printable, min_length: 30, max_length: 120), &{:lit, Jason.encode!(&1)}),
        constant({:lit, ~s("tab\\tquote\\"slash\\\\")})
      ])

    tree(
      scalar,
      fn child ->
        one_of([
          map(list_of(child, max_length: 8), &{:arr, &1}),
          map(list_of(tuple({raw_key(), child}), max_length: 6), &{:obj, &1})
        ])
      end
    )
  end

  # Few keys, so that repeats happen; some spelled with escapes.
  defp raw_key do
    member_of([
      ~s("a"),
      ~s("b"),
      ~s("0"),
      ~s("A"),
      ~s("\\u0041"),
      ~s("k.d"),
      ~s("q\\"uote"),
      ~s("é"),
      ~s("")
    ])
  end

  defp ws, do: member_of(["", "", " ", "\n", "\t ", "\r\n  "])

  defp write({:lit, text}, _ws), do: text

  defp write({:arr, items}, ws) do
    ["[", ws, Enum.map_intersperse(items, [ws, ",", ws], &write(&1, ws)), ws, "]"]
  end

  defp write({:obj, members}, ws) do
    [
      "{",
      ws,
      Enum.map_intersperse(members, [ws, ",", ws], fn {k, v} -> [k, ws, ":", ws, write(v, ws)] end),
      ws,
      "}"
    ]
  end

  defp text(tree, ws), do: IO.iodata_to_binary([ws, write(tree, ws), ws])

  # Every path into the tree, and some that lead nowhere.
  defp paths({:lit, _text}), do: [[]]

  defp paths({:arr, items}) do
    inner =
      items
      |> Enum.with_index()
      |> Enum.flat_map(fn {item, i} -> Enum.map(paths(item), &[Integer.to_string(i) | &1]) end)

    [[], [Integer.to_string(length(items))], ["-1"], ["+0"], ["a"] | inner]
  end

  defp paths({:obj, members}) do
    inner =
      Enum.flat_map(members, fn {raw, value} ->
        key = Jason.decode!(raw)
        Enum.map(paths(value), &[key | &1])
      end)

    [[], ["missing"], ["0"] | inner]
  end

  defp pieces(text, cuts) do
    cuts = cuts |> Enum.map(&rem(&1, byte_size(text) + 1)) |> Enum.sort() |> Enum.uniq()

    {pieces, last} =
      Enum.reduce(cuts, {[], 0}, fn cut, {acc, from} ->
        {[binary_part(text, from, cut - from) | acc], cut}
      end)

    Enum.reverse([binary_part(text, last, byte_size(text) - last) | pieces])
  end

  defp doc_in_pieces(text, pieces, opts) do
    scanner = Enum.reduce(pieces, JsonIndex.new(opts), &JsonIndex.feed(&2, &1))

    with {:ok, index} <- JsonIndex.finish(scanner),
         do: {:ok, %JsonDoc{source: {:inline, text}, index: index}}
  end

  defp expected(text, path) do
    {:ok, json} = JsonPath.decode(text)
    JsonPath.fetch(json, path)
  end

  ## Properties

  property "a path read through the index answers what a decode and fetch answer" do
    check all(
            tree <- tree(),
            ws <- ws(),
            min <- integer(1..64),
            every <- integer(1..4),
            cuts <- list_of(non_negative_integer(), max_length: 6),
            max_runs: 300
          ) do
      text = text(tree, ws)
      opts = [min_entry_bytes: min, checkpoint_every: every]
      assert {:ok, doc} = doc_in_pieces(text, pieces(text, cuts), opts)
      assert JsonIndex.size(doc.index) == byte_size(text)

      for path <- paths(tree) do
        assert JsonDoc.fetch(doc, path) == expected(text, path),
               "path #{inspect(path)} in #{inspect(text)}"
      end
    end
  end

  property "the index accepts what Jason accepts" do
    check all(
            tree <- tree(),
            ws <- ws(),
            at <- non_negative_integer(),
            byte <- member_of(~c"{}[],:\"\\ 01-.eEtfnulx" ++ [0, 0xFF, 0xC3]),
            edit <- member_of([:insert, :delete, :replace]),
            cuts <- list_of(non_negative_integer(), max_length: 4)
          ) do
      text = text(tree, ws)
      text = mutate(text, rem(at, byte_size(text) + 1), byte, edit)
      jason = match?({:ok, _}, Jason.decode(text))
      ours = match?({:ok, _}, doc_in_pieces(text, pieces(text, cuts), min_entry_bytes: 8))
      assert ours == jason, "#{inspect(text)}: Jason #{jason}, index #{ours}"
    end
  end

  defp mutate(text, at, byte, :insert),
    do: binary_part(text, 0, at) <> <<byte>> <> binary_part(text, at, byte_size(text) - at)

  defp mutate(text, at, _byte, _edit) when at >= byte_size(text), do: text

  defp mutate(text, at, byte, edit) do
    keep = if edit == :replace, do: <<byte>>, else: <<>>
    binary_part(text, 0, at) <> keep <> binary_part(text, at + 1, byte_size(text) - at - 1)
  end

  ## Examples

  test "texts that are not JSON" do
    for text <- [
          "",
          "   ",
          "{",
          "[1,]",
          ~s({"a"}),
          "1 2",
          ~s("abc),
          "nul",
          "[1]]",
          "{}x",
          ~s("\\ud800")
        ] do
      assert JsonIndex.build(text) == {:error, :not_json}, inspect(text)
      assert JsonDoc.open(text) == {:error, :not_json}, inspect(text)
    end
  end

  test "top-level scalars, with whitespace around them" do
    for {text, value} <- [{" 12 ", 12}, {"-0.5e2", -50.0}, {~s(\n"x"\n), "x"}, {"null", nil}] do
      assert {:ok, doc} = JsonDoc.open(text)
      assert JsonDoc.fetch(doc, []) == {:ok, value}
      assert JsonDoc.fetch(doc, ["a"]) == :error
    end
  end

  test "a small value's end is found past long strings with escapes in them" do
    long = String.duplicate("x", 40)
    text = ~s([{"a": "#{long}\\"#{long}\\\\"}, {"a": "#{long}\\\\", "b": 2}, 3])
    {:ok, doc} = JsonDoc.open(text, min_entry_bytes: 4_096)

    assert JsonDoc.fetch(doc, ["1", "b"]) == {:ok, 2}
    assert JsonDoc.fetch(doc, ["2"]) == {:ok, 3}
    assert JsonDoc.fetch(doc, ["0", "a"]) == {:ok, long <> ~s(") <> long <> "\\"}
  end

  test "the first of a repeated key is read" do
    {:ok, doc} = JsonDoc.open(~s({"a": 1, "a": 2, "\\u0062": 3, "b": 4}), min_entry_bytes: 1)
    assert JsonDoc.fetch(doc, ["a"]) == {:ok, 1}
    assert JsonDoc.fetch(doc, ["b"]) == {:ok, 3}
  end

  test "locate/2 and bytes/3 give the value's own text" do
    text = ~s({"items": [ {"id": 1}, {"id": 22, "name": "n"} ]})
    {:ok, doc} = JsonDoc.open(text)
    assert {:ok, {start, length}} = JsonDoc.locate(doc, ["items", "1"])
    assert JsonDoc.bytes(doc, start, length) == ~s({"id": 22, "name": "n"})
    assert JsonDoc.locate(doc, ["items", "2"]) == :error
  end

  test "large values get entries and checkpoints; small ones none" do
    items = for i <- 0..999, do: %{"id" => i, "pad" => String.duplicate("x", 20)}
    text = Jason.encode!(%{"items" => items})
    {:ok, index} = JsonIndex.build(text)

    # The root and the array are over 4 KiB; no record is.
    assert JsonIndex.count(index) == 2
    {0, _stop} = JsonIndex.root(index)
    assert {_stop, 1000, _at, 32} = JsonIndex.entry(index, byte_size(~s({"items":)))
    assert byte_size(index) < 600

    {:ok, doc} = JsonDoc.open(text)
    assert JsonDoc.fetch(doc, ["items", "777", "id"]) == {:ok, 777}
  end

  test "children/2 and element/3 count an array and find its elements by checkpoint" do
    text = "[" <> Enum.map_join(0..99, ", ", &~s({"n": #{&1}})) <> "]"
    {:ok, doc} = JsonDoc.open(text, min_entry_bytes: 64, checkpoint_every: 8)
    {:ok, {root, _length}} = JsonDoc.locate(doc, [])

    assert JsonDoc.children(doc, root) == 100

    for i <- [0, 7, 8, 9, 63, 99] do
      assert {:ok, {start, length}} = JsonDoc.element(doc, root, i)
      assert JsonDoc.bytes(doc, start, length) == ~s({"n": #{i}})
    end

    assert JsonDoc.element(doc, root, 100) == :error

    # A value too small for an entry has no count; its elements are still
    # found by walking it.
    {:ok, small} = JsonDoc.open(~s([1, [2, 3]]))
    {:ok, {start, _length}} = JsonDoc.locate(small, [])
    assert JsonDoc.children(small, start) == nil
    assert {:ok, span} = JsonDoc.element(small, start, 1)
    assert JsonDoc.bytes(small, elem(span, 0), elem(span, 1)) == "[2, 3]"
  end

  test "a body spooled to a file is read by position", %{tmp_dir: dir} do
    items = for i <- 0..19_999, do: %{"id" => i, "name" => "item #{i}"}
    text = Jason.encode!(%{"head" => %{"n" => 1}, "items" => items, "tail" => true})
    path = Path.join(dir, "body.json")
    File.write!(path, text)

    assert {:ok, doc} = JsonDoc.open({:file, path, byte_size(text)})

    assert JsonDoc.fetch(doc, ["items", "12345"]) ==
             {:ok, expected(text, ["items", "12345"]) |> elem(1)}

    assert JsonDoc.fetch(doc, ["tail"]) == {:ok, true}
    assert JsonDoc.fetch(doc, ["items", "20000"]) == :error

    # The whole items array, read past the 64 KiB block.
    assert {:ok, list} = JsonDoc.fetch(doc, ["items"])
    assert length(list) == 20_000
  end

  test "a file that is not JSON, and one that is gone", %{tmp_dir: dir} do
    path = Path.join(dir, "bad.json")
    File.write!(path, String.duplicate("[", 70_000))
    assert JsonDoc.open({:file, path, 70_000}) == {:error, :not_json}

    File.write!(path, ~s({"a": 1}))
    {:ok, doc} = JsonDoc.open({:file, path, 8})
    File.rm!(path)
    assert_raise File.Error, fn -> JsonDoc.fetch(doc, ["a"]) end
  end

  describe "a not-JSON verdict" do
    test "reads the very body it was found for, as a document does" do
      verdict = JsonDoc.not_json("nope")
      assert verdict == {:not_json, {:inline, "nope"}}
      assert JsonDoc.reads?(verdict, "nope")
      assert JsonDoc.reads?(verdict, {:inline, "nope"})
      refute JsonDoc.reads?(verdict, "other")
      refute JsonDoc.reads?(verdict, {:file, "/x", 4})
    end

    test "moves between a file and its bytes in memory" do
      file = {:file, "/tmp/not-json", 4}
      assert JsonDoc.in_memory(JsonDoc.not_json(file), "nope") == {:not_json, {:inline, "nope"}}
      assert JsonDoc.in_memory(JsonDoc.not_json(file), "no") == {:not_json, file}

      assert JsonDoc.on_handle(JsonDoc.not_json("nope"), [{"nope", file}]) ==
               {:not_json, file}
    end

    test "is noted and taken as a document is" do
      JsonDoc.take_built()
      :ok = JsonDoc.note_built(:request_body, JsonDoc.not_json("nope"))
      assert JsonDoc.take_built() == %{request_body: {:not_json, {:inline, "nope"}}}
    end
  end
end
