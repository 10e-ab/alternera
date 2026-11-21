defmodule AlterneraProxy.Plugins.JsonPathTest do
  @moduledoc "The paths and literals the Transform and Map plugins share."
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.JsonPath
  alias Jason.OrderedObject

  doctest JsonPath

  test "segments/1 splits a dot path; $ and blank name the root" do
    assert JsonPath.segments("user.address.city") == ["user", "address", "city"]
    assert JsonPath.segments(" $.items.0 ") == ["items", "0"]
    assert JsonPath.segments("$") == []
    assert JsonPath.segments("") == []
    assert JsonPath.segments(nil) == []
  end

  test "literal/1 reads JSON, and takes text that is not JSON as a string" do
    assert JsonPath.literal("42") == 42
    assert JsonPath.literal(~s("42")) == "42"
    assert JsonPath.literal(~s({"b": 1, "a": 2})) == %OrderedObject{values: [{"b", 1}, {"a", 2}]}
    assert JsonPath.literal("not json") == "not json"
    assert JsonPath.literal(nil) == nil
    assert JsonPath.literal(7) == 7
  end

  test "fetch/2 walks objects and array indexes" do
    {:ok, json} = JsonPath.decode(~s({"a": {"b": [10, {"c": null}]}, "a": 0}))

    assert JsonPath.fetch(json, ["a", "b", "0"]) == {:ok, 10}
    assert JsonPath.fetch(json, ["a", "b", "1", "c"]) == {:ok, nil}
    assert JsonPath.fetch(json, ["a", "b", "2"]) == :error
    assert JsonPath.fetch(json, ["a", "x"]) == :error
    assert JsonPath.fetch(json, ["a", "b", "0", "deeper"]) == :error
    assert JsonPath.fetch(json, []) == {:ok, json}
  end

  test "put/3 sets in place, appends new keys, makes objects on the way, refuses scalars" do
    {:ok, json} = JsonPath.decode(~s({"a":{"b":1},"z":null,"list":[1,2]}))

    assert {:ok, set} = JsonPath.put(json, ["a", "b"], 2)
    assert Jason.encode!(set) == ~s({"a":{"b":2},"z":null,"list":[1,2]})

    assert {:ok, set} = JsonPath.put(json, ["z", "y"], true)
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":{"y":true},"list":[1,2]})

    assert {:ok, set} = JsonPath.put(json, ["new", "deep"], "x")
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":null,"list":[1,2],"new":{"deep":"x"}})

    assert {:ok, set} = JsonPath.put(json, ["list", "1"], 9)
    assert Jason.encode!(set) == ~s({"a":{"b":1},"z":null,"list":[1,9]})

    assert JsonPath.put(json, [], 1) == {:error, "no field"}
    assert JsonPath.put(json, ["list", "5"], 1) == {:error, "no array element 5"}

    assert JsonPath.put(json, ["a", "b", "c"], 1) ==
             {:error, "c is not inside an object or array"}
  end

  test "fetch/2 walks a plain map by key" do
    assert JsonPath.fetch(%{"etag" => "v1", "a" => %{"b" => [1, 2]}}, ["a", "b", "1"]) == {:ok, 2}
    assert JsonPath.fetch(%{"etag" => "v1"}, ["missing"]) == :error
  end

  test "dig/2 reads inside a value: text as JSON first, nothing inside other text" do
    {:ok, order} = JsonPath.decode(~s({"status":"shipped","items":[{"sku":"a"}]}))

    assert JsonPath.dig(order, ["items", "0", "sku"]) == {:ok, "a"}
    assert JsonPath.dig(~s({"status":"shipped"}), ["status"]) == {:ok, "shipped"}
    assert JsonPath.dig("plain text", ["status"]) == :error
    assert JsonPath.dig("plain text", []) == {:ok, "plain text"}
    assert JsonPath.dig(42, ["a"]) == :error
  end

  test "put/3 sets by key in a plain map, making plain maps on the way" do
    assert JsonPath.put(%{"etag" => "v1"}, ["a", "b"], 1) ==
             {:ok, %{"etag" => "v1", "a" => %{"b" => 1}}}

    assert JsonPath.put(%{"a" => 5}, ["a", "b"], 1) ==
             {:error, "b is not inside an object or array"}
  end

  describe "encode/1" do
    @samples [
      nil,
      true,
      false,
      0,
      -12,
      123_456_789_012_345_678_901_234_567_890,
      1.5,
      -0.0,
      1.0e-300,
      "",
      "plain",
      "quote \" backslash \\ slash /",
      "controls \n\r\t\b\f \u0001 \u001f",
      "unicode é ✓ 𝄞 \u2028",
      [],
      %{},
      [1, "two", [3, [4, %{}]], nil],
      %{"b" => 1, "a" => [true, %{"c" => "d"}], :atom => 2, 3 => "int key"},
      %OrderedObject{values: [{"z", 1}, {"a", 2}, {"z", 3}, {"e", %OrderedObject{values: []}}]},
      [
        %OrderedObject{
          values: [{"id", 1}, {"tags", ["a", "b"]}, {"at", ~U[2026-11-19 10:00:00Z]}]
        }
      ],
      %{"when" => ~D[2026-11-19], "price" => Decimal.new("12.50")}
    ]

    test "writes what Jason writes, byte for byte" do
      for sample <- @samples do
        assert JsonPath.encode(sample) == Jason.encode(sample), inspect(sample)
        assert JsonPath.encode!(sample) == Jason.encode!(sample)
      end
    end

    test "writes a decoded body back as Jason does" do
      text =
        Jason.encode!(
          for i <- 1..500,
              do: %{"id" => i, "name" => "n#{i}", "nested" => %{"x" => [i, i * 1.5, nil]}}
        )

      {:ok, json} = JsonPath.decode(text)
      assert JsonPath.encode!(json) == Jason.encode!(json)
      assert JsonPath.encode!(json) == text
    end

    test "fails as Jason fails" do
      assert {:error, %Jason.EncodeError{}} = JsonPath.encode(<<0xFF>>)
      assert {:error, %Jason.EncodeError{}} = JsonPath.encode(%{"a" => [<<0xFF>>]})
      # A character cut short, as a body cut at a size limit leaves it.
      assert {:error, %Jason.EncodeError{}} = JsonPath.encode(<<"ab", 0xE2, 0x80>>)
      assert {:error, %Jason.EncodeError{}} = JsonPath.encode(%{"a" => <<0xC3>>})
      assert {:error, %Protocol.UndefinedError{}} = JsonPath.encode(%{"a" => {1, 2}})
      assert_raise Protocol.UndefinedError, fn -> JsonPath.encode!(self()) end
    end
  end

  test "decode/1 keeps key order and repeated keys, as Jason's ordered objects do" do
    for text <- [~s({"b":1,"a":[{"x":null}],"b":3}), " [1, {}] \n", "-0.0", ~s("\\u00e9")] do
      assert JsonPath.decode(text) == Jason.decode(text, objects: :ordered_objects)
    end

    assert {:ok, %OrderedObject{values: [{"b", 1}, {"a", 2}, {"b", 3}]}} =
             JsonPath.decode(~s({"b":1,"a":2,"b":3}))
  end

  test "decode/1 names the byte and its offset, past whitespace after the value" do
    assert {:error, %JSON.DecodeError{offset: 2} = error} = JsonPath.decode("1 2")
    assert Exception.message(error) == ~S|unexpected byte 0x32 ("2") at position 2|

    assert {:error, error} = JsonPath.decode("invalid")
    assert Exception.message(error) == ~S|unexpected byte 0x69 ("i") at position 0|

    assert {:error, error} = JsonPath.decode(<<34, 255, 34>>)
    assert Exception.message(error) == "unexpected byte 0xFF at position 1"

    assert {:error, error} = JsonPath.decode(~s("\\ud800"))
    assert Exception.message(error) =~ "unpaired surrogate"

    assert {:error, error} = JsonPath.decode("{")
    assert Exception.message(error) =~ "incomplete JSON"
  end
end
