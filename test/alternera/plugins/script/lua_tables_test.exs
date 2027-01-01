defmodule Alternera.Plugins.Script.LuaTablesTest do
  @moduledoc """
  Two shortcuts in `Script.Lua` that must stay in step with what they
  stand in for:

    * a decoded or built table is put in Luerl's table store with one
      write of our own, where `luerl_heap`'s `alloc_table/2` and
      `set_table/3` would write twice: the table must land at the same
      index and leave the store's free list and next index the same, also
      after a Luerl upgrade;
    * `json.encode` writes a string of plain printable ASCII between its
      quotes as it stands: for every byte the text must be the one
      `Plugin.JsonPath.scalar_text/1` gives, or the same error;
    * `json.decode` without the option builds a small text at once;
    * a small text decoded at once keeps its key names as the parser
      gives them: the tables must read and encode as with shared names,
      and no key order that is kept may hold the text.
  """
  use ExUnit.Case, async: true

  require Record

  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugins.Script.Lua

  Record.defrecordp(:luerl, Record.extract(:luerl, from_lib: "luerl/include/luerl.hrl"))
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

  describe "key names left as read" do
    @texts [
      ~s({"a":1,"b":{"a":2,"c":[{"a":3,"b":4},{"a":5,"b":6},{"b":7,"a":8}]}}),
      ~s({"a":1,"a":2,"b":3,"a":4}),
      ~s({"k\\u00e5":1,"":2,"a\\"b":{"":[]}}),
      ~s([{"id":1,"name":"x"},{"id":2,"name":"y"},{"name":"z","id":3}]),
      ~s({})
    ]

    test "read and encode as shared names do" do
      {st, markers} = state()

      for text <- @texts do
        {:ok, shared, shared_st} = Lua.decode_to_lua(text, st, markers, :infinity, :shared)
        {:ok, as_read, read_st} = Lua.decode_to_lua(text, st, markers, :infinity, :as_read)

        assert as_read == shared
        assert layout(read_st) == layout(shared_st)

        assert Lua.encode_lua(as_read, read_st, markers, 1_000_000) ==
                 Lua.encode_lua(shared, shared_st, markers, 1_000_000)
      end
    end

    test "a kept key order does not hold the text" do
      {st, markers} = state()
      # Long enough that a name cut from it is a reference to it.
      text =
        ~s({"first_name_of_the_record":1,"second_name_of_the_record":) <>
          String.duplicate(" ", 200) <> "2}"

      {:ok, _root, st} = Lua.decode_to_lua(text, st, markers, :infinity, :as_read)

      orders = :json_shared |> :luerl.get_private(st) |> Map.fetch!(:shapes) |> Map.keys()
      assert ["first_name_of_the_record", "second_name_of_the_record"] in orders

      for order <- orders, name <- order do
        assert :binary.referenced_byte_size(name) == byte_size(name)
      end
    end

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
