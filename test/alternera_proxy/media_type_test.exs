defmodule AlterneraProxy.MediaTypeTest do
  @moduledoc """
  `MediaType`: the essence and kind (JSON, XML) of a media type, the
  ranges of an `Accept` header in order of preference, and whether a range
  takes a type.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.MediaType

  test "essence: no parameters, trimmed, lower case" do
    assert MediaType.essence(" Application/JSON ; charset=utf-8") == "application/json"
    assert MediaType.essence(nil) == nil
  end

  test "kind: JSON and XML types, their +json and +xml suffixes, nothing else" do
    for type <- ["application/json", "text/json", "application/vnd.api+json; charset=x"],
        do: assert(MediaType.kind(type) == :json)

    for type <- ["application/xml", "TEXT/XML", "application/soap+xml", "application/atom+xml"],
        do: assert(MediaType.kind(type) == :xml)

    for type <- ["text/plain", "text/html", "application/jsonx", "*/*", "", nil],
        do: assert(MediaType.kind(type) == nil)
  end

  test "base_type of each kind" do
    assert MediaType.base_type(:json) == "application/json"
    assert MediaType.base_type(:xml) == "application/xml"
  end

  describe "accepted/1" do
    test "most preferred first, ties in the order written, q=0 left out" do
      assert MediaType.accepted("text/html, application/xml;q=0.9, application/json;q=0") ==
               ["text/html", "application/xml"]

      assert MediaType.accepted("a/b;q=0.5, c/d, e/f;q=0.5, g/h") == ["c/d", "g/h", "a/b", "e/f"]
    end

    test "parameters, case and spaces; empty ranges dropped; a bad q is 1" do
      assert MediaType.accepted(" Application/XML ; level=1 ; Q=0.4 ,, text/plain;q=x") ==
               ["text/plain", "application/xml"]

      assert MediaType.accepted("") == []
      assert MediaType.accepted(nil) == []
    end
  end

  test "matches?: the type, type/*, */*" do
    assert MediaType.matches?("*/*", "application/json")
    assert MediaType.matches?("application/*", "application/json")
    assert MediaType.matches?("application/json", "application/json")
    refute MediaType.matches?("text/*", "application/json")
    refute MediaType.matches?("application/xml", "application/json")
    refute MediaType.matches?("application/*", nil)
  end
end
