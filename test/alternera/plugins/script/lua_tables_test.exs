defmodule Alternera.Plugins.Script.LuaTablesTest do
  @moduledoc """
  Shortcuts in `Script.Lua` that must stay in step with what they stand
  in for:

    * a decoded or built table is put in Luerl's table store with one
      write of our own, where `luerl_heap`'s `alloc_table/2` and
      `set_table/3` would write twice: the table must land at the same
      index and leave the store's free list and next index the same, also
      after a Luerl upgrade;
    * `json.encode` writes a string of plain printable ASCII between its
      quotes as it stands: for every byte the text must be the one
      `Plugin.JsonPath.scalar_text/1` gives, or the same error;
    * `json.decode` without the option builds a small text at once;
    * the third object of a key order, and every later one, is that
      order's key tree with the values put in, where the first has its
      keys stored one by one: the tree must be the one `ttdict` builds,
      also after a Luerl upgrade, and no key name that is kept may hold
      the text;
    * `json.encode` writes an object of such a key order with key texts
      prepared once: the text must be the one written key by key, also
      for an object the script has changed.
  """
  use ExUnit.Case, async: true

  require Record

  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugins.Script.Lua

  Record.defrecordp(:luerl, Record.extract(:luerl, from_lib: "luerl/include/luerl.hrl"))
  Record.defrecordp(:table, Record.extract(:table, from_lib: "luerl/include/luerl.hrl"))
  Record.defrecordp(:tstruct, Record.extract(:tstruct, from_lib: "luerl/include/luerl.hrl"))

  defp state do
    {:ok, prepared} = Lua.prepare("return 1")
    {prepared.state, Lua.markers(prepared.state)}
  end

  # The store without the tables themselves: where the next table goes.
  defp layout(st) do
    tstruct(data: data, free: free, next: next) = luerl(st, :tabs)
    {data |> Map.keys() |> Enum.sort(), free, next}
  end

  # One table the way Luerl's own calls store it.
  defp luerl_alloc(st) do
    {tref, st} = :luerl_heap.alloc_table([], st)
    {tref, :luerl_heap.set_table(tref, :luerl_heap.get_table(tref, st), st)}
  end

  describe "a table stored with one write" do
    test "lands where alloc_table would put it, on a fresh store" do
      {st, markers} = state()
      {expected, expected_st} = luerl_alloc(st)

      for text <- ["[]", "{}"] do
        assert {:ok, ^expected, decoded_st} = Lua.decode_to_lua(text, st, markers)
        assert layout(decoded_st) == layout(expected_st)
      end
    end

    test "takes a freed index first, as alloc_table does" do
      {st, markers} = state()
      {first, st} = :luerl_heap.alloc_table([], st)
      {second, st} = :luerl_heap.alloc_table([], st)
      st = :luerl_heap.free_table(second, :luerl_heap.free_table(first, st))

      {expected, expected_st} = luerl_alloc(st)
      assert expected in [first, second]

      assert {:ok, ^expected, decoded_st} = Lua.decode_to_lua("{}", st, markers)
      assert layout(decoded_st) == layout(expected_st)

      # And the one after it: the other freed index, then the next new one.
      {expected, expected_st} = luerl_alloc(expected_st)
      assert {:ok, ^expected, decoded_st} = Lua.decode_to_lua("[]", decoded_st, markers)
      assert layout(decoded_st) == layout(expected_st)

      {expected, expected_st} = luerl_alloc(expected_st)
      assert {:ok, ^expected, decoded_st} = Lua.decode_to_lua("{}", decoded_st, markers)
      assert layout(decoded_st) == layout(expected_st)
    end

    test "allocates several tables in the order alloc_table would" do
      {st, markers} = state()

      # Inner containers close first: three tables, the root last.
      assert {:ok, root, decoded_st} = Lua.decode_to_lua(~s({"a":[1],"b":{"c":2}}), st, markers)

      {_first, expected_st} = luerl_alloc(st)
      {_second, expected_st} = luerl_alloc(expected_st)
      {third, expected_st} = luerl_alloc(expected_st)

      assert root == third
      assert layout(decoded_st) == layout(expected_st)

      # The tables are ordinary ones: Luerl reads them and a script's
      # write goes through its own calls.
      inner = :luerl_heap.raw_get_table_key(root, "b", decoded_st)
      assert :luerl_heap.raw_get_table_key(inner, "c", decoded_st) == 2

      edited_st = :luerl_heap.raw_set_table_key(inner, "d", 3, decoded_st)
      assert Lua.encode_lua(root, edited_st, markers, 1_000) == ~s({"a":[1],"b":{"c":2,"d":3}})
    end
  end

  describe "a string written by json.encode" do
    # What `scalar_text/1` does with it: its text, or the error it raises.
    defp reference(value) do
      {:ok, JsonPath.scalar_text(value)}
    rescue
      error -> {:error, error.__struct__, Exception.message(error)}
    end

    defp encoded(value, st, markers) do
      {:ok, Lua.encode_lua(value, st, markers, 1_000)}
    rescue
      error -> {:error, error.__struct__, Exception.message(error)}
    end

    test "is scalar_text's, for every byte, alone and inside other text" do
      {st, markers} = state()

      for byte <- 0..255, value <- [<<byte>>, <<"a", byte, "z">>, <<byte, byte>>] do
        assert encoded(value, st, markers) == reference(value),
               "byte #{byte} in #{inspect(value, binaries: :as_binaries)}"
      end
    end

    # A string is tested seven bytes at a time, then byte by byte: every
    # byte at every place of strings on both sides of one and two sevens,
    # and two odd bytes in one seven.
    test "is scalar_text's for every byte at every place of a longer string" do
      {st, markers} = state()

      for length <- [6, 7, 8, 13, 14, 15], place <- 0..(length - 1), byte <- 0..255 do
        value =
          String.duplicate("a", place) <> <<byte>> <> String.duplicate("a", length - place - 1)

        assert encoded(value, st, markers) == reference(value),
               "byte #{byte} at #{place} of #{length}"
      end

      for first <- 0..255, second <- [0x1F, 0x20, ?", ?\\, 0x7E, 0x7F, 0x80, 0xFF] do
        value = <<"ab", first, second, "cde">>
        assert encoded(value, st, markers) == reference(value), "bytes #{first} and #{second}"
      end
    end

    test "is scalar_text's for an empty string, UTF-8 and escapes" do
      {st, markers} = state()

      for value <- ["", " ", "plain text 123", "é ✓ 😀", ~s(a"b), "a\\b", "a/b", "a\nb", "\u007F"] do
        assert encoded(value, st, markers) == reference(value)
      end
    end

    test "is scalar_text's for a key too" do
      {st, markers} = state()

      for key <- ["plain", "", ~s(q"q), "a\\b", "tab\there", "é", "\u007F", "a/b"] do
        {:ok, root, decoded_st} =
          Lua.decode_to_lua(
            IO.iodata_to_binary(["{", JsonPath.scalar_text(key), ":1}"]),
            st,
            markers
          )

        assert Lua.encode_lua(root, decoded_st, markers, 1_000) ==
                 IO.iodata_to_binary(["{", JsonPath.scalar_text(key), ":1}"])
      end
    end
  end

  # The key tree of an object whose keys are `names`, in the order
  # `json.decode` stores them: last to first.
  defp stored_one_by_one(names) do
    names
    |> Enum.with_index(1)
    |> Enum.reverse()
    |> Enum.reduce(:ttdict.new(), fn {name, value}, dict -> :ttdict.store(name, value, dict) end)
  end

  defp dict(tref, st), do: tref |> :luerl_heap.get_table(st) |> table(:d)

  defp shared(st, kind), do: :json_shared |> :luerl.get_private(st) |> Map.fetch!(kind)

  # What a script returns for `body`.
  defp run(source, body) do
    {:ok, prepared} = Lua.prepare(source)

    env = %{
      req: %{headers: %{}, query: %{}, body: body, content_type: "application/json"},
      res: nil,
      vars: %{},
      mode: :string,
      own: :req
    }

    Lua.run(prepared, env, 64_000_000)
  end

  describe "objects with the same keys" do
    test "get the tree ttdict builds, for every number of keys and any order of them" do
      :rand.seed(:exsss, {1, 2, 3})

      for count <- 0..40, _round <- 1..5 do
        names = 1..count//1 |> Enum.map(&"k#{&1}") |> Enum.shuffle()
        {st, markers} = state()

        object =
          "{" <>
            (names |> Enum.with_index(1) |> Enum.map_join(",", fn {n, v} -> ~s("#{n}":#{v}) end)) <>
            "}"

        {:ok, root, st} = Lua.decode_to_lua("[#{object},#{object},#{object}]", st, markers)
        array = root |> :luerl_heap.get_table(st) |> table(:a)

        for at <- 1..3,
            do: assert(dict(:array.get(at, array), st) == stored_one_by_one(names))

        args = names |> Enum.with_index(1) |> Enum.flat_map(fn {n, v} -> [n, v] end)
        {[built], st} = Lua.lua_obj(args, st)
        assert dict(built, st) == stored_one_by_one(names)
        assert [{^names, {^names, _tree, _texts, _count}}] = Map.to_list(shared(st, :shapes))
      end
    end

    test "keep a repeated key's first value and its first place" do
      text = ~s([{"a":1,"b":2},{"a":3,"b":4},{"a":5,"a":6,"b":7},{"a":8,"b":9,"a":10}])

      assert {:ok, ~s([{"a":1,"b":2},{"a":3,"b":4},{"a":5,"b":7},{"a":8,"b":9}]), _type} =
               run("return json.encode(json.decode(req.body))", text)
    end

    test "are apart from one another: a change to one leaves the others" do
      source = """
      local t = json.decode(req.body)
      t[2].a = "changed"
      t[3].c = "added"
      t[4].b = nil
      t[5].b = nil
      t[5].d = "instead"
      local o = {}
      for i = 1, 3 do o[i] = obj("x", i, "y", i) end
      o[2].y = nil
      return json.encode(arr(t, o))
      """

      assert {:ok, text, _type} =
               run(source, "[" <> Enum.map_join(1..6, ",", &~s({"a":#{&1},"b":#{&1}})) <> "]")

      assert text ==
               ~s([[{"a":1,"b":1},{"a":"changed","b":2},{"a":3,"b":3,"c":"added"},{"a":4},) <>
                 ~s({"a":5,"d":"instead"},{"a":6,"b":6}],[{"x":1,"y":1},{"x":2},{"x":3,"y":3}]])
    end

    test "nested in one another, each with a key changed for another, are written once each" do
      source = """
      local t = obj("child", 0, "a", 0)
      for i = 1, 60 do
        t = obj("child", t, "a", i)
        t.a = nil
        t.b = i
      end
      return json.encode(t)
      """

      # Written again at each level this would take 2^60 steps.
      assert {:ok, text, _type} = run(source, "")
      assert String.starts_with?(text, ~s({"child":{"child":))

      assert String.ends_with?(
               text,
               ~s({"child":0,"a":0},"b":1},"b":2}) <> Enum.map_join(3..60, &~s(,"b":#{&1}}))
             )
    end

    test "are refused past 512 levels, also when the innermost holds only a number" do
      nested = fn levels ->
        run(
          """
          local t = obj("v", 1)
          for i = 2, #{levels} do t = obj("v", t) end
          return json.encode(t)
          """,
          ""
        )
      end

      assert {:ok, text, _type} = nested.(512)
      assert text == String.duplicate(~s({"v":), 512) <> "1" <> String.duplicate("}", 512)
      assert {:error, error} = nested.(513)
      assert inspect(error) =~ "nesting deeper than 512 levels"
    end

    test "are written the same whatever their key names hold" do
      for key <- ["plain", "", ~s(q"q), "a\\b", "tab\there", "é", "\u007F", "a/b"] do
        object = IO.iodata_to_binary(["{", JsonPath.scalar_text(key), ~s(:1,"z":2})])
        text = "[#{object},#{object},#{object}]"

        assert {:ok, ^text, _type} = run("return json.encode(json.decode(req.body))", text)
      end
    end

    test "a key that is not text is an error once it is written, not before" do
      make = ~s|local a, b = obj("\\255", 1), obj("\\255", 2)|
      assert {:ok, "built", _type} = run(make <> ~s| return "built"|, "")

      assert {:error, _reason} = first = result(run(~s|return json.encode(obj("\\255", 1))|, ""))
      assert result(run(make <> " return json.encode(b)", "")) == first
    end

    test "count against the size limit as written key by key" do
      {st, markers} = state()
      text = ~s([{"name":"ab","n":1},{"name":"cd","n":2},{"name":"ef","n":3}])
      {:ok, root, st} = Lua.decode_to_lua(text, st, markers)

      # The names and the strings count: 3 * (4 + 1 + 2).
      assert Lua.encode_lua(root, st, markers, 21) == text
      assert catch_throw(Lua.encode_lua(root, st, markers, 20)) == {:too_large, 20}
    end

    test "are written the same when there are more key orders than are kept" do
      objects = for i <- 1..300, _again <- 1..3, do: ~s({"k#{i}":1,"same":[{"n":#{i}}]})
      text = "[" <> Enum.join(objects, ",") <> "]"

      assert {:ok, ^text, _type} = run("return json.encode(json.decode(req.body))", text)
    end

    test "no kept key name holds the text, and keys few objects have keep no tree" do
      {st, markers} = state()
      # Long enough that a name cut from it is a reference to it.
      record = ~s({"first_name_of_the_record":1,"second_name_of_the_record":2})
      text = "[#{record},#{record},#{String.duplicate(" ", 200)}#{record},{\"only\":1}]"
      {:ok, root, st} = Lua.decode_to_lua(text, st, markers)

      names = ["first_name_of_the_record", "second_name_of_the_record"]
      shapes = shared(st, :shapes)
      assert map_size(shapes) == 2
      assert %{^names => {^names, tree, _texts, 2}, ["only"] => ["only"]} = shapes

      third = :array.get(3, root |> :luerl_heap.get_table(st) |> table(:a))

      kept =
        (shapes |> Map.keys() |> List.flatten()) ++
          :ttdict.fetch_keys(tree) ++ :ttdict.fetch_keys(dict(third, st))

      for name <- kept, do: assert(:binary.referenced_byte_size(name) == byte_size(name))
    end
  end

  defp result({:error, %{message: message}}), do: {:error, message}
  defp result(result), do: result

  describe "json.decode" do
    test "json.decode without the option builds a small text at once and a larger one lazily" do
      {st, _markers} = state()
      record = fn i -> ~s({"id":#{i},"name":"n#{i}","tags":["a","b"]}) end
      small = "[" <> Enum.map_join(1..50, ",", record) <> "]"
      large = "[" <> Enum.map_join(1..1_200, ",", record) <> "]"
      limit = Lua.eager_default_bytes()
      assert byte_size(small) <= limit and byte_size(large) > limit

      lazy_tables = fn text, option ->
        {args, st} =
          case option do
            nil ->
              {[text], st}

            lazy ->
              {options, st} = :luerl_heap.alloc_table([{"lazy", lazy}], st)
              {[text, options], st}
          end

        {[_root], st} = Lua.lua_json_decode(args, st)
        map_size(:luerl.get_private(:json_lazy, st) || %{})
      end

      assert lazy_tables.(small, nil) == 0
      assert lazy_tables.(large, nil) > 0
      # The option decides whatever the size.
      assert lazy_tables.(small, true) > 0
      assert lazy_tables.(large, false) == 0
    end

    test "json.decode with lazy = false gives the same body back either side of the size" do
      small =
        ~s({"orders":[) <> Enum.map_join(1..20, ",", &~s({"id":#{&1},"name":"n#{&1}"})) <> "]}"

      large =
        ~s({"orders":[) <>
          Enum.map_join(1..4_000, ",", &~s({"id":#{&1},"name":"n#{&1}"})) <> "]}"

      assert byte_size(small) < 65_536 and byte_size(large) > 65_536

      for text <- [small, large] do
        {:ok, prepared} = Lua.prepare("return json.encode(json.decode(req.body, {lazy = false}))")

        env = %{
          req: %{headers: %{}, query: %{}, body: text, content_type: "application/json"},
          res: nil,
          vars: %{},
          mode: :string,
          own: :req
        }

        assert {:ok, ^text, _content_type} = Lua.run(prepared, env, 64_000_000)
      end
    end
  end
end
