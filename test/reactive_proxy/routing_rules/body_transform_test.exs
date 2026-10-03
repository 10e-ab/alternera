defmodule ReactiveProxy.RoutingRules.BodyTransformTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.RoutingRules.BodyTransform

  defp body(action, attrs), do: Map.merge(%{"type" => "body", "action" => action}, attrs)

  defp run(input, transformations), do: BodyTransform.apply(input, transformations)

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

  describe "json_merge" do
    test "merges recursively, keeping existing keys in place" do
      input = ~s({"a":{"x":1,"y":2},"b":1})

      assert run(input, [body("json_merge", %{"value" => ~s({"a":{"y":3,"z":4},"c":5})})]) ==
               {~s({"a":{"x":1,"y":3,"z":4},"b":1,"c":5}), []}
    end
  end

  describe "re-encoding" do
    test "a duplicated key stays twice; set changes the first, remove removes both" do
      input = ~s({"a":1,"a":2,"b":1e3})

      assert run(input, [body("json_set", %{"field" => "a", "value" => "9"})]) ==
               {~s({"a":9,"a":2,"b":1.0e3}), []}

      assert run(input, [body("json_remove", %{"field" => "a"})]) == {~s({"b":1.0e3}), []}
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

  describe "for_rules/2" do
    test "collects body transformations per side, in rule order" do
      rules = [
        %{
          request_transformations: [
            %{"type" => "headers", "add" => %{"x" => "1"}},
            body("append", %{"value" => "1"})
          ],
          response_transformations: [body("prepend", %{"value" => "r"})]
        },
        %{
          request_transformations: [body("append", %{"value" => "2"})],
          response_transformations: nil
        }
      ]

      assert [%{"value" => "1"}, %{"value" => "2"}] = BodyTransform.for_rules(rules, :request)
      assert [%{"value" => "r"}] = BodyTransform.for_rules(rules, :response)
    end

    test "reads the older map form" do
      rules = [%{request_transformations: %{"body" => %{"action" => "replace", "value" => "x"}}}]

      assert [%{"type" => "body", "action" => "replace"}] =
               BodyTransform.for_rules(rules, :request)
    end
  end

  describe "validate/1" do
    test "accepts each action with what it needs" do
      assert :ok = BodyTransform.validate(body("replace", %{"value" => ""}))
      assert :ok = BodyTransform.validate(body("regex_replace", %{"pattern" => "a"}))
      assert :ok = BodyTransform.validate(body("json_set", %{"field" => "a", "value" => "1"}))
      assert :ok = BodyTransform.validate(body("json_merge", %{"value" => ~s({"a":1})}))
    end

    test "refuses what would always be skipped" do
      assert {:error, _} = BodyTransform.validate(body("regex_replace", %{"pattern" => "("}))
      assert {:error, _} = BodyTransform.validate(body("regex_replace", %{}))
      assert {:error, _} = BodyTransform.validate(body("json_remove", %{"field" => ""}))
      assert {:error, _} = BodyTransform.validate(body("json_merge", %{"value" => "[1]"}))
      assert {:error, _} = BodyTransform.validate(body("xml_set", %{}))
    end
  end
end
