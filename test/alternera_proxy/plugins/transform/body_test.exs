defmodule AlterneraProxy.Plugins.Transform.BodyTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Transform
  defp body(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  defp run(input, transformations), do: Transform.Body.apply(input, transformations)

  describe "text" do
    test "replace, append and prepend, in order" do
      assert run("middle", [
               body("prepend", %{"value" => "<"}),
               body("append", %{"value" => ">"})
             ]) == {"<middle>", []}

      assert run("anything", [body("replace", %{"value" => "new"})]) == {"new", []}
    end

    test "regex_replace" do
      assert run("a1b22c333", [
               body("regex_replace", %{"pattern" => "\\d+", "replacement" => "#"})
             ]) ==
               {"a#b#c#", []}
    end

    test "a pattern that backtracks catastrophically is stopped, skipped and reported" do
      body = String.duplicate("a", 40) <> "!"

      assert {^body,
              [%{action: "regex_replace", reason: "pattern exceeded the backtracking limit"}]} =
               run(body, [body("regex_replace", %{"pattern" => "(a+)+$", "replacement" => "x"})])
    end

    test "the replacement keeps Elixir's back-reference syntax" do
      assert run("key=value", [
               body("regex_replace", %{"pattern" => "(\\w+)=(\\w+)", "replacement" => "\\2=\\1"})
             ]) == {"value=key", []}
    end

    test "a regex that does not compile is skipped and reported" do
      assert {"keep", [%{action: "regex_replace", reason: "pattern does not compile"}]} =
               run("keep", [body("regex_replace", %{"pattern" => "(", "replacement" => ""})])
    end
  end

  describe "json_set" do
    test "replaces a value in place and keeps key order" do
      input = ~s({"b":1,"a":{"x":1,"y":2},"c":3})

      assert run(input, [body("json_set", %{"field" => "a.x", "value" => "42"})]) ==
               {~s({"b":1,"a":{"x":42,"y":2},"c":3}), []}
    end

    test "reads the value as JSON, and sets text that is not JSON as a string" do
      assert {~s({"a":"text"}), []} =
               run(~s({"a":1}), [body("json_set", %{"field" => "a", "value" => "text"})])

      assert {~s({"a":"42"}), []} =
               run(~s({"a":1}), [body("json_set", %{"field" => "a", "value" => ~s("42")})])

      assert {~s({"a":{"k":[1]}}), []} =
               run(~s({"a":1}), [body("json_set", %{"field" => "a", "value" => ~s({"k":[1]})})])
    end

    test "creates missing objects along the path, at the end" do
      assert run(~s({"a":1}), [body("json_set", %{"field" => "$.b.c", "value" => "true"})]) ==
               {~s({"a":1,"b":{"c":true}}), []}
    end

    test "skips rather than replace a value in the way, and fills a null one" do
      input = ~s({"a":"keep","n":null})

      assert {^input, [%{action: "json_set", reason: "b is not inside an object or array"}]} =
               run(input, [body("json_set", %{"field" => "a.b", "value" => "1"})])

      assert run(input, [body("json_set", %{"field" => "n.b", "value" => "1"})]) ==
               {~s({"a":"keep","n":{"b":1}}), []}
    end

    test "addresses array elements by index" do
      input = ~s({"items":[{"p":1},{"p":2}]})

      assert run(input, [body("json_set", %{"field" => "items.1.p", "value" => "9"})]) ==
               {~s({"items":[{"p":1},{"p":9}]}), []}

      assert {^input, [%{action: "json_set"}]} =
               run(input, [body("json_set", %{"field" => "items.5.p", "value" => "9"})])
    end
  end

  describe "json_remove" do
    test "removes a nested key and leaves a missing one alone" do
      input = ~s({"user":{"name":"a","password":"s"},"z":1})

      assert run(input, [body("json_remove", %{"field" => "user.password"})]) ==
               {~s({"user":{"name":"a"},"z":1}), []}

      assert run(input, [body("json_remove", %{"field" => "user.missing"})]) ==
               {~s({"user":{"name":"a","password":"s"},"z":1}), []}
    end

    test "removes an array element" do
      assert run(~s({"l":[1,2,3]}), [body("json_remove", %{"field" => "l.0"})]) ==
               {~s({"l":[2,3]}), []}
    end
  end

  describe "json_rename" do
    defp rename(input, field, to),
      do: run(input, [body("json_rename", %{"field" => field, "to" => to})])

    test "renames a key where it stands" do
      assert rename(~s({"a":1,"b":2,"c":3}), "b", "x") == {~s({"a":1,"x":2,"c":3}), []}

      assert rename(~s({"u":{"name":"Ada","age":3}}), "$.u.name", "u.full_name") ==
               {~s({"u":{"full_name":"Ada","age":3}}), []}
    end

    test "renames inside an array element" do
      assert rename(~s({"l":[{"a":1},{"a":2}]}), "l.1.a", "l.1.b") ==
               {~s({"l":[{"a":1},{"b":2}]}), []}
    end

    test "replaces a key that already has the new name" do
      assert rename(~s({"a":1,"b":2}), "a", "b") == {~s({"b":1}), []}
      assert rename(~s({"b":2,"a":1}), "a", "b") == {~s({"b":1}), []}
    end

    test "moves the value to another path, creating objects along it" do
      assert rename(~s({"a":{"x":1},"z":0}), "a.x", "b.y") == {~s({"a":{},"z":0,"b":{"y":1}}), []}
    end

    test "leaves the body alone when the field is the same" do
      assert rename(~s({"a":1}), "a", "$.a") == {~s({"a":1}), []}
    end

    test "skips a field that does not exist" do
      assert {~s({"a":1}), [%{action: "json_rename", reason: "field b not found"}]} =
               rename(~s({"a":1}), "b", "c")
    end

    test "skips a move through a scalar, leaving the body unchanged" do
      assert {~s({"a":1,"s":"x"}), [%{action: "json_rename"}]} =
               rename(~s({"a":1,"s":"x"}), "a", "s.y")
    end
  end

  describe "json_merge" do
    test "merges recursively, keeping existing keys in place" do
      input = ~s({"a":{"x":1,"y":2},"b":1})

      assert run(input, [body("json_merge", %{"value" => ~s({"a":{"y":3,"z":4},"c":5})})]) ==
               {~s({"a":{"x":1,"y":3,"z":4},"b":1,"c":5}), []}
    end
  end

  describe "untouched bytes" do
    test "a duplicated key stays twice; set changes the first, remove removes both" do
      input = ~s({"a":1,"a":2,"b":1e3})

      assert run(input, [body("json_set", %{"field" => "a", "value" => "9"})]) ==
               {~s({"a":9,"a":2,"b":1e3}), []}

      assert run(input, [body("json_remove", %{"field" => "a"})]) == {~s({"b":1e3}), []}
    end

    test "only the values an action changes are written; the rest keeps its bytes" do
      input = ~s({ "price": 1.50,\n  "name": "Caf\\u00e9", "tags": ["a"] })

      assert run(input, [
               body("json_set", %{"field" => "price", "value" => "2"}),
               body("json_merge", %{"value" => ~s({"extra": {"x": 1}})}),
               body("json_rename", %{"field" => "tags", "to" => "labels"})
             ]) ==
               {~s({ "price": 2,\n  "name": "Caf\\u00e9", "labels": ["a"],"extra":{"x":1} }), []}
    end
  end

  describe "a body that is not a JSON object" do
    test "skips JSON transformations and reports why" do
      for input <- ["not json", "[1,2]", ""] do
        assert {^input, [%{action: "json_remove", reason: reason}]} =
                 run(input, [body("json_remove", %{"field" => "a"})])

        assert reason in ["body is not JSON", "body is not a JSON object"]
      end
    end

    test "still runs the text transformations around them" do
      assert {"x!", [%{action: "json_set"}]} =
               run("x", [
                 body("json_set", %{"field" => "a", "value" => "1"}),
                 body("append", %{"value" => "!"})
               ])
    end
  end

  describe "validate/1" do
    test "accepts each action with what it needs" do
      assert :ok = Transform.Body.validate(body("replace", %{"value" => ""}))
      assert :ok = Transform.Body.validate(body("regex_replace", %{"pattern" => "a"}))
      assert :ok = Transform.Body.validate(body("json_set", %{"field" => "a", "value" => "1"}))
      assert :ok = Transform.Body.validate(body("json_merge", %{"value" => ~s({"a":1})}))
      assert :ok = Transform.Body.validate(body("json_rename", %{"field" => "a", "to" => "b"}))
    end

    test "refuses what would always be skipped" do
      assert {:error, _} = Transform.Body.validate(body("regex_replace", %{"pattern" => "("}))
      assert {:error, _} = Transform.Body.validate(body("regex_replace", %{}))
      assert {:error, _} = Transform.Body.validate(body("json_remove", %{"field" => ""}))
      assert {:error, _} = Transform.Body.validate(body("json_merge", %{"value" => "[1]"}))

      assert {:error, "json_rename needs a new field"} =
               Transform.Body.validate(body("json_rename", %{"field" => "a"}))

      assert {:error, _} = Transform.Body.validate(body("json_rename", %{"to" => "a"}))
      assert {:error, _} = Transform.Body.validate(body("xml_set", %{}))
    end
  end

  describe "apply_with_doc/3" do
    alias AlterneraProxy.Plugin.JsonDoc

    test "edits the document it is given and answers the one it leaves" do
      text = ~s({"a": 1.50, "b": 2})
      {:ok, doc} = JsonDoc.open(text)

      assert {body, %JsonDoc{} = left, []} =
               Transform.Body.apply_with_doc(
                 text,
                 [body("json_set", %{"field" => "b", "value" => "3"})],
                 doc
               )

      assert body == ~s({"a": 1.50, "b": 3})
      assert JsonDoc.reads?(left, body)

      # A text action replaces the bytes: no document is left for them.
      assert {_body, nil, []} =
               Transform.Body.apply_with_doc(text, [body("append", %{"value" => " "})], doc)
    end

    test "answers the verdict that a body is not JSON, and every JSON action skips on it" do
      actions = [
        body("json_set", %{"field" => "a", "value" => "1"}),
        body("json_remove", %{"field" => "b"})
      ]

      assert {"nope", {:not_json, _source} = verdict, skipped} =
               Transform.Body.apply_with_doc("nope", actions, nil)

      assert Enum.map(skipped, & &1.reason) == ["body is not JSON", "body is not JSON"]

      assert {"nope", ^verdict, _skipped} =
               Transform.Body.apply_with_doc("nope", actions, verdict)
    end
  end
end
