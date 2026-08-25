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
    # these positions have no per-element path. What must NEVER happen is
    # offering one the remover ignores: the review modal turns each suggestion
    # into an "Ignore" button, and a no-op path writes itself into
    # `ignore_fields`, strips nothing, and leaves the assertion failing.
    test "a root-level array suggests nothing — there is no removable path" do
      assert IgnoreFields.suggest(~s([{"id":"1"}]), ~s([{"id":"2"}])) == []
    end

    test "a root-level array that grew an element suggests nothing" do
      # The case from the field: ignoring "$" would strip the whole body and
      # make the assertion vacuous, and the remover cannot apply it anyway.
      assert IgnoreFields.suggest(~s(["zu"]), ~s(["zu",{"hej":1}])) == []
    end

    test "an array directly inside an array reports the nearest REMOVABLE ancestor" do
      expected = ~s({"rows":[[{"id":"1"}]]})
      actual = ~s({"rows":[[{"id":"2"}]]})

      # "$.rows[*]" parses to a terminal array wildcard, which `remove_path/2`
      # rewrites with `remove_path(element, [])` — identity. "$.rows" deletes.
      assert IgnoreFields.suggest(expected, actual) == ["$.rows"]
    end
  end

  describe "removable?/1" do
    test "a plain key path is removable" do
      assert IgnoreFields.removable?("$.a")
      assert IgnoreFields.removable?("$.meta.updated_at")
      assert IgnoreFields.removable?("$.items[*].id")
      assert IgnoreFields.removable?("a")
    end

    test "the root is not removable" do
      refute IgnoreFields.removable?("$")
      refute IgnoreFields.removable?("$.")
      refute IgnoreFields.removable?("")
    end

    test "a terminal array wildcard is not removable" do
      refute IgnoreFields.removable?("$.rows[*]")
      refute IgnoreFields.removable?("$.a[*].b[*]")
    end

    test "non-binaries are not removable" do
      refute IgnoreFields.removable?(nil)
      refute IgnoreFields.removable?(:a)
    end
  end

  describe "every suggestion is actually applicable" do
    # The contract the module promises. Each suggestion must be removable AND
    # applying the whole set must make the two sides compare equal — otherwise
    # the chip is decoration.
    for {label, expected, actual} <- [
          {"value drift", ~s({"a":1,"ts":"x"}), ~s({"a":1,"ts":"y"})},
          {"key on one side", ~s({"a":1}), ~s({"a":1,"trace":"t"})},
          {"nested drift", ~s({"meta":{"at":1}}), ~s({"meta":{"at":2}})},
          {"array element field", ~s({"items":[{"id":"1"}]}), ~s({"items":[{"id":"2"}]})},
          {"array length change", ~s({"items":[1]}), ~s({"items":[1,2]})},
          {"type change", ~s({"a":{"b":1}}), ~s({"a":[1]})},
          {"array inside array", ~s({"rows":[[1]]}), ~s({"rows":[[2]]})}
        ] do
      test "#{label}" do
        suggestions = IgnoreFields.suggest(unquote(expected), unquote(actual))

        assert suggestions != []
        assert Enum.all?(suggestions, &IgnoreFields.removable?/1)

        joined = Enum.join(suggestions, ", ")
        {:ok, e} = Jason.decode(unquote(expected))
        {:ok, a} = Jason.decode(unquote(actual))

        assert IgnoreFields.strip(e, joined) == IgnoreFields.strip(a, joined),
               "ignoring #{joined} did not reconcile the bodies"
      end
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

  describe "keys that contain a dot" do
    # `@odata.etag` and friends: without a quoted form the dot reads as
    # nesting, so the path parsed to `@odata` -> `etag`, matched nothing, and
    # removed nothing — silently. The review modal made it worse by SUGGESTING
    # `$.@odata.etag`, a path its own remover could not apply.
    @body %{"@odata.etag" => "W/\"aaa\"", "PartNo" => "300011133"}

    test "every quoted form addresses the key itself" do
      for path <- [
            ~s($.["@odata.etag"]),
            ~s($.['@odata.etag']),
            "$.'@odata.etag'",
            ~s($."@odata.etag"),
            ~s(["@odata.etag"])
          ] do
        assert IgnoreFields.strip(@body, path) == %{"PartNo" => "300011133"},
               "#{path} should have removed the dotted key"

        assert IgnoreFields.removable?(path)
      end
    end

    test "the unquoted form still means nesting" do
      # Unchanged on purpose: `$.a.b` must keep addressing a nested key.
      assert IgnoreFields.strip(@body, "$.@odata.etag") == @body
      assert IgnoreFields.strip(%{"a" => %{"b" => 1}}, "$.a.b") == %{"a" => %{}}
    end

    test "suggest/2 emits a form the remover can apply" do
      changed = %{@body | "@odata.etag" => "W/\"bbb\""}

      assert [suggested] = IgnoreFields.suggest(@body, changed)
      assert suggested == ~s($.["@odata.etag"])

      assert IgnoreFields.strip(@body, suggested) == %{"PartNo" => "300011133"}
    end

    test "nested and array positions quote too" do
      assert IgnoreFields.suggest(%{"a" => %{"b.c" => 1}}, %{"a" => %{"b.c" => 2}}) ==
               [~s($.a.["b.c"])]

      assert IgnoreFields.suggest(%{"v" => [%{"x.y" => 1}]}, %{"v" => [%{"x.y" => 2}]}) ==
               [~s($.v[*].["x.y"])]

      # And they round-trip through the remover.
      assert IgnoreFields.strip(%{"a" => %{"b.c" => 1, "d" => 2}}, ~s($.a.["b.c"])) ==
               %{"a" => %{"d" => 2}}
    end

    test "a plain key is never quoted" do
      assert IgnoreFields.suggest(%{"a" => %{"b" => 1}}, %{"a" => %{"b" => 2}}) == ["$.a.b"]
    end

    test "a comma inside a quoted key survives the list split" do
      assert IgnoreFields.parse(~s($.["a,b"], $.c)) == [~s($.["a,b"]), "$.c"]
    end

    test "a key carrying both quote styles is not offered" do
      refute IgnoreFields.removable?(~s($.["it's \"odd\""]))
    end

    test "flatten_path/1 resolves quotes for string comparers" do
      assert IgnoreFields.flatten_path(~s($.["@odata.etag"])) == "@odata.etag"
      assert IgnoreFields.flatten_path("$.items[*].id") == "items[*].id"
      assert IgnoreFields.flatten_path("$.a.b") == "a.b"
    end
  end
end
