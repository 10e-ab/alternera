defmodule AlterneraProxy.Pipelines.DeclarationsTest do
  @moduledoc """
  A pipeline's declared parameters (spec 059 FR-001, FR-007, FR-010):
  the stored shape and its save errors, the four types' conversions, and
  binding a call's inputs (defaults, required, undeclared names).
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias AlterneraProxy.LogLevelHelpers
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Plugin.Location

  @greeting [
    %{"name" => "name", "required" => true, "description" => "the name to greet"},
    %{"name" => "lang", "default" => "en", "description" => "sv, de or en"}
  ]

  describe "errors/1" do
    test "a valid list has none" do
      assert Declarations.errors(@greeting) == []
      assert Declarations.errors([]) == []
      assert Declarations.errors(nil) == []
    end

    test "a bad name, a name twice, an unknown key, an unknown type" do
      for {list, text} <- [
            {[%{"name" => "1st"}], "a letter or _ first"},
            {[%{"name" => "a"}, %{"name" => "a"}], "declared twice"},
            {[%{"name" => "a", "flavour" => "x"}], "unknown key"},
            {[%{"name" => "a", "type" => "date"}], "text, number, boolean or json"},
            {[%{"name" => "a", "required" => "yes"}], "required is true or false"},
            {[%{"name" => "a", "description" => 1}], "description is text"},
            {["a"], "an object with a name"}
          ] do
        assert [message | _] = Declarations.errors(list), inspect(list)
        assert message =~ text
      end
    end

    test "a required parameter with a default is refused" do
      assert [message] =
               Declarations.errors([%{"name" => "a", "required" => true, "default" => "x"}])

      assert message =~ "a default makes it optional"
    end

    test "a default that does not convert to its type is refused" do
      assert [message] =
               Declarations.errors([%{"name" => "n", "type" => "number", "default" => "abc"}])

      assert message =~ "default"
      assert message =~ "number"
    end

    test "a default over the variable cap is refused" do
      big = String.duplicate("x", Location.max_var_bytes() + 1)
      assert [message] = Declarations.errors([%{"name" => "a", "default" => big}])
      assert message =~ "more than"
    end

    test "at most 32" do
      list = for i <- 1..33, do: %{"name" => "p#{i}"}
      assert [message] = Declarations.errors(list)
      assert message =~ "at most 32"
    end
  end

  describe "normalize/1" do
    test "string keys, trimmed names, the defaults made explicit" do
      assert Declarations.normalize([%{name: " lang ", default: "en"}]) == [
               %{
                 "name" => "lang",
                 "required" => false,
                 "type" => "text",
                 "kind" => "input",
                 "default" => "en",
                 "description" => ""
               }
             ]
    end
  end

  describe "convert/2" do
    test "text takes text as is and encodes any other value" do
      assert Declarations.convert("x", "text") == {:ok, "x"}
      assert Declarations.convert("", "text") == {:ok, ""}
      assert Declarations.convert(12, "text") == {:ok, "12"}
      assert Declarations.convert(%{"a" => 1}, "text") == {:ok, ~s({"a":1})}
    end

    test "number takes a number or a text that reads as one" do
      assert Declarations.convert(12, "number") == {:ok, 12}
      assert Declarations.convert(1.5, "number") == {:ok, 1.5}
      assert Declarations.convert("20", "number") == {:ok, 20}
      assert Declarations.convert("-1.25", "number") == {:ok, -1.25}
      assert Declarations.convert("1.5e-3", "number") == {:ok, 0.0015}
      assert Declarations.convert(".5", "number") == :error
      assert Declarations.convert("1.", "number") == :error
      # A float past the largest double does not parse: refused, no crash.
      assert Declarations.convert("1e999", "number") == :error
      assert Declarations.convert("twelve", "number") == :error
      assert Declarations.convert("12abc", "number") == :error
      assert Declarations.convert("", "number") == :error
      assert Declarations.convert(true, "number") == :error
    end

    test "boolean takes true, false and their text" do
      assert Declarations.convert(true, "boolean") == {:ok, true}
      assert Declarations.convert("false", "boolean") == {:ok, false}
      assert Declarations.convert("yes", "boolean") == :error
      assert Declarations.convert(1, "boolean") == :error
    end

    test "json takes any value and parses a text" do
      assert Declarations.convert(~s([{"ok":true}]), "json") == {:ok, [%{"ok" => true}]}
      assert Declarations.convert([1], "json") == {:ok, [1]}
      assert Declarations.convert(nil, "json") == {:ok, nil}
      assert Declarations.convert("{oops", "json") == :error
    end
  end

  describe "CallInputs.node_refs/2" do
    test "names a node by its id, or by its path when it has none" do
      read = fn id ->
        step = %{"plugin" => "respond", "settings" => %{"body" => "${input.x}"}}
        if id, do: Map.put(step, "id", id), else: step
      end

      assert CallInputs.node_refs([read.("answer"), read.(nil)], :before) ==
               [{"answer", ["x"]}, {"before/1", ["x"]}]
    end
  end

  describe "bind/3" do
    test "an omitted optional parameter gets its default" do
      assert Declarations.bind(@greeting, %{"name" => "ada"}, "example · greeting") ==
               {:ok, %{"name" => "ada", "lang" => "en"}}
    end

    test "an empty text is a value and replaces the default (FR-010)" do
      assert Declarations.bind(@greeting, %{"name" => "ada", "lang" => ""}, "g") ==
               {:ok, %{"name" => "ada", "lang" => ""}}
    end

    test "an optional parameter with no default stays missing" do
      assert Declarations.bind([%{"name" => "x"}], %{}, "g") == {:ok, %{}}
    end

    test "a missing required parameter" do
      assert {:error, message} = Declarations.bind(@greeting, %{}, "example · greeting")
      assert message == "name is required by example · greeting"
    end

    test "a name not declared" do
      assert {:error, message} =
               Declarations.bind(@greeting, %{"name" => "a", "nmae" => "b"}, "example · greeting")

      assert message =~ "example · greeting takes no parameter nmae"
      assert message =~ "declared: name, lang"
    end

    test "a value is converted to its type, and one that does not convert fails" do
      limit = [%{"name" => "limit", "type" => "number", "default" => 10}]

      assert Declarations.bind(limit, %{"limit" => "20"}, "list") == {:ok, %{"limit" => 20}}
      assert Declarations.bind(limit, %{}, "list") == {:ok, %{"limit" => 10}}

      assert {:error, message} = Declarations.bind(limit, %{"limit" => "twenty"}, "list")
      assert message =~ "limit must be a number for list"
      refute message =~ "twenty"
    end

    test "a pipeline with no declaration binds the inputs as passed" do
      assert Declarations.bind([], %{"any" => "x"}, "g") == {:ok, %{"any" => "x"}}
      assert Declarations.bind(nil, %{"any" => "x"}, "g") == {:ok, %{"any" => "x"}}
    end
  end

  describe "kinds (spec 059 Q10, spec 063 D5)" do
    @health [
      %{"name" => "name", "required" => true, "kind" => "input"},
      %{"name" => "health", "type" => "json", "required" => true, "kind" => "inner"},
      %{"name" => "path", "kind" => "inner", "default" => "/"}
    ]

    test "a kind is input or inner; an inner parameter takes a default" do
      assert Declarations.errors(@health) == []
      assert [message] = Declarations.errors([%{"name" => "x", "kind" => "outer"}])
      assert message =~ "the kind is input or inner"
    end

    test "the kinds of spec 059 are refused, naming the new kind" do
      assert [message] = Declarations.errors([%{"name" => "x", "kind" => "call"}])
      assert message =~ "kind call is now input"

      assert [message] = Declarations.errors([%{"name" => "x", "kind" => "wrapper"}])
      assert message =~ "kind wrapper is now inner"
    end

    test "a name is declared once, whatever its kind" do
      list = [%{"name" => "x"}, %{"name" => "x", "kind" => "inner"}]
      assert [message] = Declarations.errors(list)
      assert message =~ "declared twice"
    end

    test "input_parameters/1 and inner_parameters/1 filter by kind, input the default" do
      list = @health ++ [%{"name" => "z"}]
      assert Declarations.names(Declarations.input_parameters(list)) == ["name", "z"]
      assert Declarations.names(Declarations.inner_parameters(list)) == ["health", "path"]
    end

    test "a call binds the input parameters; an inner parameter reads its default" do
      # A call skips the callee's Continue, so nothing inside fills `health`.
      assert Declarations.bind(@health, %{"name" => "ada"}, "w") ==
               {:ok, %{"name" => "ada", "path" => "/"}}
    end

    test "a caller passing an inner parameter is refused, naming who fills it" do
      assert {:error, message} =
               Declarations.bind(@health, %{"name" => "a", "health" => "{}"}, "w")

      assert message =~ "health is an inner parameter of w"
    end

    test "inner_input/2: what the pipelines inside wrote, converted, else the default" do
      assert Declarations.inner_input(@health, %{"health" => ~s({"ok":true})}) ==
               %{"health" => %{"ok" => true}, "path" => "/"}

      assert Declarations.inner_input(@health, nil) == %{"path" => "/"}
      assert Declarations.inner_input([%{"name" => "name"}], %{"name" => "x"}) == nil
    end

    test "check_inner/4: a required one missing or not converting is an error" do
      assert Declarations.check_inner(@health, %{"health" => %{}}, "w", "e") == :ok

      assert {:error, message} = Declarations.check_inner(@health, %{}, "w", "e")
      assert message =~ "health is an inner parameter of w and e did not fill it"

      assert {:error, message} =
               Declarations.check_inner(@health, %{"health" => "{x"}, "w", "e")

      assert message =~ "health must be a json for w"
    end
  end

  describe "schemas on json parameters" do
    @order %{"type" => "object", "required" => ["id"]}

    test "a schema is a schema name or an object, only on a json parameter" do
      json = &[Map.merge(%{"name" => "order", "type" => "json"}, &1)]

      assert Declarations.errors(json.(%{"schema" => "orders/Order"})) == []
      assert Declarations.errors(json.(%{"schema" => @order})) == []

      assert [error] = Declarations.errors([%{"name" => "n", "schema" => @order}])
      assert error =~ "only a json parameter has a schema"

      assert [error] = Declarations.errors(json.(%{"schema" => "a b"}))
      assert error =~ "no schema name"

      assert [error] = Declarations.errors(json.(%{"schema" => %{"type" => "nope"}}))
      assert error =~ "the schema is not valid"

      assert [error] = Declarations.errors(json.(%{"schema" => @order, "default" => %{}}))
      assert error =~ "the default does not match the schema: $: missing id"
    end

    test "normalize keeps the schema" do
      [entry] =
        Declarations.normalize([%{"name" => "order", "type" => "json", "schema" => "Order"}])

      assert entry["schema"] == "Order"
    end

    test "a bound value is held to its schema; the message never shows it" do
      parameters = [%{"name" => "order", "type" => "json", "schema" => @order}]

      assert {:ok, %{"order" => %{"id" => 1}}} =
               Declarations.bind(parameters, %{"order" => ~s({"id": 1})}, "orders")

      assert {:error, message} =
               Declarations.bind(parameters, %{"order" => ~s({"secret": "s3cr3t"})}, "orders")

      assert message == "order for orders: does not match its schema: $: missing id"
    end

    test "a name not read from the registry, or one that failed, refuses the value" do
      unread = [%{"name" => "order", "type" => "json", "schema" => "Order"}]
      assert {:error, message} = Declarations.bind(unread, %{"order" => "{}"}, "orders")
      assert message =~ "its schema Order was not read from the registry"

      failed = [
        %{
          "name" => "order",
          "type" => "json",
          "schema" => %{"$ref" => "registry:Order"},
          "schema_error" => "no schema named Order in the registry"
        }
      ]

      assert {:error, message} = Declarations.bind(failed, %{"order" => "{}"}, "orders")
      assert message =~ "its schema could not be read: no schema named Order"
    end

    test "constant_schema_check/3 holds a constant to its resolved schema" do
      lookup = fn
        "Order" -> {:ok, @order}
        _name -> :error
      end

      named = %{"name" => "order", "type" => "json", "schema" => "Order"}
      written = %{"name" => "order", "type" => "json", "schema" => @order}

      for parameter <- [named, written] do
        assert :ok = Declarations.constant_schema_check(parameter, ~s({"id":1}), lookup)

        assert {:error, "does not match its schema: $: missing id"} =
                 Declarations.constant_schema_check(parameter, "{}", lookup)

        # A template is known only when the call runs; a value that does
        # not convert is refused by the type check.
        assert :ok = Declarations.constant_schema_check(parameter, "${input.x}", lookup)
        assert :ok = Declarations.constant_schema_check(parameter, "not json", lookup)
      end

      missing = %{"name" => "order", "type" => "json", "schema" => "Missing"}
      LogLevelHelpers.raise_module_level(Declarations, :warning)

      log =
        capture_log(fn ->
          assert :ok = Declarations.constant_schema_check(missing, "{}", lookup)
        end)

      assert log =~ "The schema of parameter order did not resolve"
      assert :ok = Declarations.constant_schema_check(%{"name" => "x"}, "{}", lookup)

      # Resolved once and handed on, as a save does for many Calls.
      resolved = Declarations.resolve_schema(named, lookup)
      assert {:ok, _schema} = resolved

      assert {:error, "does not match its schema: $: missing id"} =
               Declarations.constant_schema_check(named, "{}", resolved)
    end

    test "constant_check/3 holds a schedule's value as a run stores it: text first" do
      lookup = fn
        "Order" -> {:ok, @order}
        _name -> :error
      end

      order = %{"name" => "order", "type" => "json", "schema" => "Order"}
      count = %{"name" => "count", "type" => "number"}

      assert :ok = Declarations.constant_check(order, ~s({"id":1}), lookup)
      assert :ok = Declarations.constant_check(count, 3, lookup)
      assert :ok = Declarations.constant_check(count, "${input.n}", lookup)

      assert {:error, "must be text, true, false or a number" <> _rest} =
               Declarations.constant_check(order, %{"id" => 1}, lookup)

      assert {:error, "is not a number: " <> _rest} =
               Declarations.constant_check(count, "three", lookup)

      assert {:error, "does not match its schema: $: missing id"} =
               Declarations.constant_check(order, "{}", lookup)

      # A JSON number or boolean for a json parameter is checked as the
      # text a run stores, which converts back to the same value.
      for raw <- [3, 1.5, true] do
        assert {:error, "does not match its schema: $: " <> _} =
                 Declarations.constant_check(order, raw, lookup)

        assert {:error, "does not match its schema: $: " <> _} =
                 Declarations.constant_schema_check(order, raw, lookup)
      end
    end

    test "an inner parameter is held to its schema" do
      parameters = [
        %{"name" => "health", "type" => "json", "kind" => "inner", "schema" => @order}
      ]

      assert :ok = Declarations.check_inner(parameters, %{"health" => %{"id" => 1}}, "w", "e")

      assert {:error, message} =
               Declarations.check_inner(parameters, %{"health" => %{}}, "w", "e")

      assert message == "health for w, from e: does not match its schema: $: missing id"
    end
  end
end
