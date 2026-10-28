defmodule AlterneraProxyWeb.Tests.BodyPathSuggestionsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Testing.IgnoreRuleMatcher
  alias AlterneraProxy.Testing.ResponseDiffer
  alias AlterneraProxyWeb.Tests.BodyPathSuggestions

  defp json(body), do: %{response_text_body: body, response_content_type: "application/json"}

  defp rules(paths),
    do: %{"body" => %{"ignored_field_patterns" => Enum.map(paths, &%{"path" => &1})}}

  test "changed paths come first, each group sorted" do
    mock = json(~s({"b":1,"a":1,"gone":true,"obj":{"x":1}}))
    live = json(~s({"b":2,"a":1,"new":true,"obj":{"x":1}}))

    assert BodyPathSuggestions.suggest(mock, live, nil) ==
             ["$.b", "$.gone", "$.new", "$.a", "$.obj", "$.obj.x"]
  end

  test "arrays are written [*], nested arrays collapse, scalar elements add no path" do
    mock = json(~s({"items":[{"id":1,"tags":["a"]}],"grid":[[{"v":1}]]}))

    assert BodyPathSuggestions.suggest(mock, nil, nil) ==
             ["$.grid", "$.grid[*].v", "$.items", "$.items[*].id", "$.items[*].tags"]
  end

  test "a scalar array whose elements change counts as changed" do
    mock = json(~s({"tags":["a"],"k":1}))
    live = json(~s({"tags":["b"],"k":1}))

    assert BodyPathSuggestions.suggest(mock, live, nil) == ["$.tags", "$.k"]
  end

  test "keys carrying path syntax are quoted; unrepresentable keys are left out" do
    mock = json(~s({"@odata.etag":"1","it's":1,"plain":1,"a\\"b":1,"":1}))

    assert BodyPathSuggestions.suggest(mock, nil, nil) ==
             [~s($."it's"), "$.'@odata.etag'", "$.plain"]
  end

  test "paths covered by an ignore rule, and everything below them, are left out" do
    mock = json(~s({"meta":{"ts":1,"id":2},"price":1}))

    assert BodyPathSuggestions.suggest(mock, nil, rules(["$.meta"])) == ["$.price"]
  end

  test "non-JSON bodies yield nothing" do
    xml = %{response_text_body: "<a><b>1</b></a>", response_content_type: "application/xml"}
    assert BodyPathSuggestions.suggest(xml, xml, nil) == []

    broken = json("{not json")
    assert BodyPathSuggestions.suggest(broken, nil, nil) == []
  end

  test "the cap holds" do
    body = Map.new(1..400, &{"k#{&1}", &1}) |> Jason.encode!()

    assert length(BodyPathSuggestions.suggest(json(body), nil, nil)) ==
             BodyPathSuggestions.max_suggestions()
  end

  # The point of the syntax: a suggestion submitted as a rule covers the
  # change the body diff reports for it.
  test "every changed suggestion, used as a rule, covers its diff field" do
    old = ~s({"@odata.etag":"1","it's":1,"rows":[{"ts":1}],"k":{"v":1}})
    new = ~s({"@odata.etag":"2","it's":2,"rows":[{"ts":2}],"k":{"v":2}})
    diff = ResponseDiffer.diff_bodies(old, new, "application/json")

    assert IgnoreRuleMatcher.uncovered_json_diff_paths(diff, rules([])) != []

    changed =
      BodyPathSuggestions.suggest(json(old), json(new), nil)
      |> Enum.filter(&(&1 in [~s($.'@odata.etag'), ~s($."it's"), "$.rows[*].ts", "$.k.v"]))

    assert length(changed) == 4

    for path <- changed do
      covered = IgnoreRuleMatcher.uncovered_json_diff_paths(diff, rules([path]))
      assert length(covered) == 3, "#{path} covered #{inspect(covered)}"
    end

    assert IgnoreRuleMatcher.uncovered_json_diff_paths(diff, rules(changed)) == []
  end

  describe "paths/1" do
    test "writes each body path for Ignore fields and for a JSONPath" do
      body =
        ~s({"a":{"b":1},"@odata.etag":"x","grid":[[{"v":1}]],"o'k":1,"user-agent":2,"$ref":3})

      assert BodyPathSuggestions.paths(body) == %{
               ignore: [
                 ~s($."o'k"),
                 "$.$ref",
                 "$.'@odata.etag'",
                 "$.a",
                 "$.a.b",
                 "$.grid",
                 "$.grid[*].v",
                 "$.user-agent"
               ],
               jsonpath: [
                 "$.a",
                 "$.a.b",
                 "$.grid",
                 "$.grid[*][*].v",
                 "$.user-agent",
                 ~s($["$ref"]),
                 ~s($["@odata.etag"]),
                 ~s($["o'k"])
               ]
             }
    end

    test "every JSONPath reads back the value it names" do
      json = %{
        "a" => %{"b" => 1},
        "@odata.etag" => "x",
        "grid" => [[%{"v" => 5}]],
        ~s(q"z) => 2,
        "o'k" => 3
      }

      body = Jason.encode!(json)

      for path <- BodyPathSuggestions.paths(body).jsonpath do
        assert {:ok, value} = Warpath.query(json, path)
        refute value in [nil, []], "#{path} reads nothing"
      end
    end

    test "a key holding a comma is left out of the Ignore fields paths only" do
      paths = BodyPathSuggestions.paths(~s({"a,b": {"c": 1}, "d": 2}))

      assert paths.ignore == ["$.d"]
      assert paths.jsonpath == ["$.d", ~s($["a,b"]), ~s($["a,b"].c)]
    end

    test "a body that is not a JSON object or array has no paths" do
      for body <- [nil, "", "plain text", "<xml/>", "42", ~s("str"), "{not json"] do
        assert BodyPathSuggestions.paths(body) == %{ignore: [], jsonpath: []}
      end
    end
  end
end
