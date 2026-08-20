defmodule ReactiveProxy.Testing.Assertions.IgnoreFieldsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Testing.Assertions.IgnoreFields

  describe "parse/1" do
    test "splits and trims, dropping blanks" do
      assert IgnoreFields.parse("$.a, $.b.c ,, $.d") == ["$.a", "$.b.c", "$.d"]
    end

    test "handles absent or non-string values" do
      assert IgnoreFields.parse(nil) == []
      assert IgnoreFields.parse("") == []
      assert IgnoreFields.parse(%{}) == []
    end
  end

  describe "merge/2" do
    test "appends without disturbing existing order" do
      assert IgnoreFields.merge("$.b, $.a", ["$.c"]) == "$.b, $.a, $.c"
    end

    test "drops duplicates and blanks" do
      assert IgnoreFields.merge("$.a", ["$.a", " ", "$.b"]) == "$.a, $.b"
    end

    test "starts from nothing" do
      assert IgnoreFields.merge(nil, ["$.a"]) == "$.a"
    end
  end

  describe "suggest/2 — the drift that started this" do
    test "suggests only the fields that actually differ" do
      expected =
        ~s({"code":"APP:CONFLICT","client_request_id":"johan-540a","correlation_id":"9bcb"})

      actual =
        ~s({"code":"APP:CONFLICT","client_request_id":"johan-034b","correlation_id":"ad35"})

      assert IgnoreFields.suggest(expected, actual) == [
               "$.client_request_id",
               "$.correlation_id"
             ]
    end

    test "a timestamp-only drift suggests just the timestamp" do
      expected = ~s({"engineering_revision":"1","created_date":"2026-08-20T10:46:26Z"})
      actual = ~s({"engineering_revision":"1","created_date":"2026-08-20T10:46:51Z"})

      assert IgnoreFields.suggest(expected, actual) == ["$.created_date"]
    end
  end

  describe "suggest/2 — shapes" do
    test "identical bodies suggest nothing" do
      assert IgnoreFields.suggest(~s({"a":1}), ~s({"a":1})) == []
    end

    test "nested differences get their full path" do
      expected = ~s({"meta":{"updated_at":"1","kind":"x"}})
      actual = ~s({"meta":{"updated_at":"2","kind":"x"}})

      assert IgnoreFields.suggest(expected, actual) == ["$.meta.updated_at"]
    end

    test "a key on only one side is suggested too" do
      assert IgnoreFields.suggest(~s({"a":1}), ~s({"a":1,"trace":"t"})) == ["$.trace"]
      assert IgnoreFields.suggest(~s({"a":1,"legacy":"l"}), ~s({"a":1})) == ["$.legacy"]
    end

    test "array elements use the [*] wildcard the remover understands" do
      expected = ~s({"items":[{"id":"1","name":"n"},{"id":"2","name":"m"}]})
      actual = ~s({"items":[{"id":"9","name":"n"},{"id":"8","name":"m"}]})

      assert IgnoreFields.suggest(expected, actual) == ["$.items[*].id"]
    end

    test "an array whose length changed is suggested whole" do
      expected = ~s({"items":[{"id":"1"}]})
      actual = ~s({"items":[{"id":"1"},{"id":"2"}]})

      assert IgnoreFields.suggest(expected, actual) == ["$.items"]
    end

    test "a type change is reported at that path" do
      assert IgnoreFields.suggest(~s({"a":1}), ~s({"a":"1"})) == ["$.a"]
      assert IgnoreFields.suggest(~s({"a":{"b":1}}), ~s({"a":[1]})) == ["$.a"]
    end

    test "accepts already-decoded terms" do
      assert IgnoreFields.suggest(%{"a" => 1}, %{"a" => 2}) == ["$.a"]
    end

    test "undecodable bodies suggest nothing rather than guessing" do
      assert IgnoreFields.suggest("not json", ~s({"a":1})) == []
      assert IgnoreFields.suggest(~s({"a":1}), "not json") == []
      assert IgnoreFields.suggest(nil, nil) == []
    end
  end

  describe "suggest/2 — paths the remover cannot express" do
    # `remove_path/2` reaches an array through its map key ("items[*]"), so
    # these positions have no expressible path. Reporting the nearest
    # addressable ancestor is honest; emitting "$[*].id" would look actionable
    # and silently do nothing.
    test "a root-level array reports the root, not a per-element path" do
      assert IgnoreFields.suggest(~s([{"id":"1"}]), ~s([{"id":"2"}])) == ["$"]
    end

    test "an array directly inside an array reports the addressable ancestor" do
      expected = ~s({"rows":[[{"id":"1"}]]})
      actual = ~s({"rows":[[{"id":"2"}]]})

      assert IgnoreFields.suggest(expected, actual) == ["$.rows[*]"]
    end
  end

  describe "paths/1" do
    test "normalises the stored tenant shape" do
      assert IgnoreFields.paths([
               %{"path" => " $.a ", "reason" => "x"},
               %{"path" => "$.b"}
             ]) == ["$.a", "$.b"]
    end

    test "accepts plain strings and drops junk" do
      assert IgnoreFields.paths(["$.a", "", %{"nope" => 1}, "$.a"]) == ["$.a"]
      assert IgnoreFields.paths(nil) == []
      assert IgnoreFields.paths("nonsense") == []
    end
  end

  describe "apply_global/2" do
    @structure %{
      "assertions" => [
        %{"id" => "a", "type" => "response_body", "operator" => "equals"},
        %{"id" => "b", "type" => "status_code", "operator" => "equals"}
      ],
      "groups" => [
        %{
          "assertions" => [
            %{
              "id" => "c",
              "type" => "request_body",
              "operator" => "equals",
              "ignore_fields" => "$.own"
            }
          ],
          "groups" => []
        }
      ]
    }

    defp ignore_fields_by_id(structure) do
      flat =
        structure["assertions"] ++
          Enum.flat_map(structure["groups"], & &1["assertions"])

      Map.new(flat, &{&1["id"], &1["ignore_fields"]})
    end

    test "reaches body assertions at every depth" do
      result = IgnoreFields.apply_global(@structure, [%{"path" => "$.created_date"}])
      by_id = ignore_fields_by_id(result)

      assert by_id["a"] == "$.created_date"
      assert by_id["c"] =~ "$.created_date"
    end

    test "leaves non-body assertions alone" do
      result = IgnoreFields.apply_global(@structure, ["$.created_date"])

      refute Map.has_key?(
               Enum.find(result["assertions"], &(&1["id"] == "b")),
               "ignore_fields"
             )
    end

    test "extends an assertion's own ignore_fields rather than replacing it" do
      result = IgnoreFields.apply_global(@structure, ["$.created_date"])

      assert ignore_fields_by_id(result)["c"] == "$.own, $.created_date"
    end

    test "no global paths is a no-op" do
      assert IgnoreFields.apply_global(@structure, []) == @structure
      assert IgnoreFields.apply_global(@structure, nil) == @structure
    end

    test "does not duplicate a path the assertion already ignores" do
      result = IgnoreFields.apply_global(@structure, ["$.own"])

      assert ignore_fields_by_id(result)["c"] == "$.own"
    end
  end
end
