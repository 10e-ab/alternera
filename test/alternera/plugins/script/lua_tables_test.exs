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
      `Plugin.JsonPath.scalar_text/1` gives, or the same error.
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
end
