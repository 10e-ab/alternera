defmodule Alternera.JsonSchemaRefOnceTest do
  @moduledoc """
  A recursive schema that branches is checked in time that grows with the
  value, not with the ways through the schema, and answers as `JSV` does on
  its own (`JsonSchema.RefOnce`).
  """
  use ExUnit.Case, async: true

  alias Alternera.JsonSchema
  alias Alternera.JsonSchema.RefOnce

  @draft_07 "http://json-schema.org/draft-07/schema#"
  @draft_2020_12 "https://json-schema.org/draft/2020-12/schema"
  @dialects [{@draft_07, "definitions"}, {@draft_2020_12, "$defs"}]

  describe "a tagged union of nodes that hold nodes" do
    # Without the kept results depth 16 took 300 ms and each level doubled
    # it, so depth 24 would take over a minute.
    for {dialect, defs} <- @dialects, keyword <- ["oneOf", "anyOf"] do
      test "#{keyword} under #{defs} is checked at any depth" do
        schema = union(unquote(dialect), unquote(defs), unquote(keyword))

        for depth <- [3, 16, 24, 200] do
          assert :ok = in_time(fn -> JsonSchema.run(schema, nested(depth, "leaf")) end)

          assert {:error, [%{path: "$", message: message}]} =
                   in_time(fn -> JsonSchema.run(schema, nested(depth, "other")) end)

          assert message == "matches none of #{unquote(keyword)}"
        end
      end
    end
  end

  describe "repeated/1" do
    test "names the references of a cycle that branches" do
      for {dialect, defs} <- @dialects do
        assert MapSet.size(repeated(union(dialect, defs, "oneOf"))) == 1
      end

      # Through schemas of their own, as an OpenAPI document writes them.
      node = fn name -> %{"$ref" => "#/definitions/#{name}"} end

      assert %{
               "$ref" => "#/definitions/node",
               "definitions" => %{
                 "node" => %{"oneOf" => [node.("and"), node.("or"), node.("leaf")]},
                 "and" => %{"properties" => %{"args" => %{"items" => node.("node")}}},
                 "or" => %{"properties" => %{"args" => %{"items" => node.("node")}}},
                 "leaf" => %{"type" => "string"}
               }
             }
             |> repeated()
             |> MapSet.size() == 3

      # Each on a cycle of its own, the first leading into the second.
      step = fn name -> %{"properties" => %{"c" => node.(name)}} end

      assert %{
               "$ref" => "#/definitions/one",
               "definitions" => %{
                 "one" => %{"anyOf" => [step.("one"), step.("two")]},
                 "two" => step.("two")
               }
             }
             |> repeated()
             |> MapSet.size() == 2
    end

    test "names none for a list of itself, for shared schemas, a dynamic reference or a cast" do
      assert repeated(%{"properties" => %{"next" => %{"$ref" => "#"}}}) == MapSet.new()

      money = %{"$ref" => "#/definitions/money"}

      assert repeated(%{
               "properties" => %{"net" => money, "gross" => money},
               "definitions" => %{"money" => %{"type" => "number"}}
             }) == MapSet.new()

      again = %{"items" => %{"$dynamicRef" => "#node"}}

      assert repeated(%{
               "$schema" => @draft_2020_12,
               "$dynamicAnchor" => "node",
               "anyOf" => [again, again]
             }) == MapSet.new()

      # A cast changes the value the references after it read.
      {:ok, root} = build(any_json())
      assert MapSet.size(RefOnce.repeated(root)) == 1
      assert RefOnce.repeated(%{root | has_casts: true}) == MapSet.new()
    end
  end

  # Each of these took time with the square of the value, or ran out of
  # memory, when a result was kept by the value's whole path.
  describe "a wide or deep value costs what it costs JSV alone" do
    test "lists deep down, and under a long name" do
      wide = List.duplicate([[1]], 20_000)

      assert :ok = in_time(fn -> JsonSchema.run(any_json(), deep(5_000, wide)) end)
      assert :ok = in_time(fn -> JsonSchema.run(any_json(), deep(50_000, 1)) end)

      # The list's own schema is no reference, so its name is not marked.
      named = %{String.duplicate("x", 300_000) => wide}
      assert :ok = in_time(fn -> JsonSchema.run(any_json(), named) end)
    end

    test "a schema on a cycle of its own beside the one that branches" do
      schema =
        any_json()
        |> Map.put("$ref", "#/$defs/link")
        |> put_in(["$defs", "link"], %{
          "properties" => %{"next" => to("link"), "value" => to("any")}
        })

      value = Enum.reduce(1..10_000, %{}, &%{"next" => &2, "value" => [[&1]]})
      assert :ok = in_time(fn -> JsonSchema.run(schema, value) end)
    end

    test "under unevaluatedProperties" do
      again = %{"^c" => to("n")}

      schema = %{
        "$schema" => @draft_2020_12,
        "$ref" => "#/$defs/n",
        "$defs" => %{
          "n" => %{
            "type" => ["object", "array", "integer"],
            "properties" => %{"c" => to("n")},
            "patternProperties" => again,
            "items" => to("n"),
            "unevaluatedProperties" => false
          }
        }
      }

      value = Enum.reduce(1..200, 1, fn _, inner -> %{"c" => inner} end)
      assert :ok = in_time(fn -> JsonSchema.run(schema, value) end)
      assert :ok = in_time(fn -> JsonSchema.run(schema, List.duplicate([[1]], 20_000)) end)
    end
  end

  test "an error below kept references names its place" do
    schema = %{
      "allOf" => [%{"$ref" => "#/definitions/n"}],
      "definitions" => %{
        "n" => %{
          "type" => "object",
          "properties" => %{
            "l" => %{"$ref" => "#/definitions/n"},
            "r" => %{"type" => "array", "items" => %{"$ref" => "#/definitions/n"}}
          }
        }
      }
    }

    assert {:error, [%{path: "$.l.r[1].l", message: "type must be object"}]} =
             JsonSchema.run(schema, %{"l" => %{"r" => [%{}, %{"l" => 1}]}})
  end

  test "a check inside another leaves the other's results" do
    repeated = repeated(any_json())

    RefOnce.run(repeated, fn ->
      before = Process.get({RefOnce, :kept})
      assert before

      RefOnce.run(MapSet.new(), fn -> refute Process.get({RefOnce, :kept}) end)
      RefOnce.run(repeated, fn -> :ok end)
      assert Process.get({RefOnce, :kept}) == before
    end)

    refute Process.get({RefOnce, :kept})
  end

  test "a name under propertyNames is told from a member's value at the same path" do
    text = %{"$ref" => "#/definitions/text"}

    schema = %{
      "propertyNames" => text,
      "additionalProperties" => text,
      "definitions" => %{
        "text" => %{
          "anyOf" => [
            %{"maxLength" => 1},
            %{"type" => "array", "items" => %{"allOf" => [text, text]}}
          ]
        }
      }
    }

    assert MapSet.size(repeated(schema)) == 1

    assert {:error, errors} = JsonSchema.run(schema, %{"long" => "long"})

    assert Enum.sort(Enum.map(errors, & &1.message)) == [
             "matches none of anyOf",
             "name does not match propertyNames"
           ]
  end

  test "random recursive schemas answer as JSV does alone" do
    :rand.seed(:exsss, {1, 2, 3})

    kept =
      for n <- 1..1_500, reduce: 0 do
        kept ->
          {dialect, defs} = Enum.at(@dialects, rem(n, 2))
          schema = random_schema(dialect, defs)

          case JSV.build(schema, default_meta: @draft_07) do
            {:ok, alone} ->
              {:ok, built} = build(schema)
              repeated = RefOnce.repeated(built)

              for _ <- 1..4 do
                value = random_value(3)

                assert answer(fn -> JSV.validate(value, alone) end) ==
                         answer(fn ->
                           RefOnce.run(repeated, fn -> JSV.validate(value, built) end)
                         end),
                       "#{inspect(schema)} on #{inspect(value)}"
              end

              if MapSet.size(repeated) > 0, do: kept + 1, else: kept

            {:error, _not_a_schema} ->
              kept
          end
      end

    assert kept > 200
  end

  # ---- Helpers ------------------------------------------------------------------

  defp in_time(fun) do
    task = Task.async(fun)
    {:ok, result} = Task.yield(task, 2_000) || {:ok, {:killed, Task.shutdown(task, :brutal_kill)}}
    result
  end

  defp build(schema),
    do: JSV.build(schema, default_meta: @draft_07, vocabularies: RefOnce.vocabularies())

  defp repeated(schema) do
    {:ok, root} = build(schema)
    RefOnce.repeated(root)
  end

  # What a check says: its errors with the errors inside them, at every level
  # and in order. `JSV` 0.28 raises for some values that `contains` meets
  # after another failure; then both do.
  defp answer(fun) do
    case fun.() do
      {:ok, value} -> {:ok, value}
      {:error, error} -> {:error, told(error.errors)}
    end
  rescue
    error in MatchError -> {:raised, error.__struct__}
  end

  # A kept failure stands for the errors in it.
  defp told({RefOnce, _number, errors}), do: told(errors)

  defp told(%JSV.Validator.Error{args: args} = error) do
    inner =
      for {name, value} <- args do
        case {name, value} do
          {:invalidated, failed} ->
            {name, for({index, errors} <- failed, do: {index, told(errors)})}

          {name, errors} when name in [:after_errors, :err_if_errors] ->
            {name, told(errors)}

          {name, _places} when name in [:validated, :ok_if] ->
            name

          other ->
            other
        end
      end

    {error.kind, RefOnce.path(error.data_path), error.data, error.schema_path,
     :propertyNames in List.wrap(error.eval_path), inner}
  end

  defp told(errors) when is_list(errors), do: errors |> List.flatten() |> Enum.map(&told/1) |> List.flatten()

  defp to(name), do: %{"$ref" => "#/$defs/#{name}"}

  # Any value, lists and objects by references of their own.
  defp any_json do
    %{
      "$schema" => @draft_2020_12,
      "$ref" => "#/$defs/any",
      "$defs" => %{
        "any" => %{
          "anyOf" => [
            %{"type" => "array", "items" => to("any")},
            %{
              "type" => "object",
              "additionalProperties" => %{"type" => "array", "items" => to("any")}
            },
            %{"type" => "integer"}
          ]
        }
      }
    }
  end

  defp deep(depth, inner), do: Enum.reduce(1..depth, inner, fn _, inner -> [inner] end)

  defp union(dialect, defs, keyword) do
    node = %{"$ref" => "#/#{defs}/node"}

    branch = fn op ->
      %{
        "type" => "object",
        "required" => ["op", "args"],
        "properties" => %{
          "op" => %{"const" => op},
          "args" => %{"type" => "array", "items" => node}
        }
      }
    end

    leaf = %{"required" => ["op"], "properties" => %{"op" => %{"const" => "leaf"}}}

    %{
      "$schema" => dialect,
      "$ref" => "#/#{defs}/node",
      defs => %{"node" => %{keyword => [branch.("and"), branch.("or"), leaf]}}
    }
  end

  defp nested(0, leaf), do: %{"op" => leaf}

  defp nested(depth, leaf),
    do: %{"op" => Enum.at(["and", "or"], rem(depth, 2)), "args" => [nested(depth - 1, leaf)]}

  defp random_schema(dialect, defs) do
    Map.merge(random(2, defs), %{
      "$schema" => dialect,
      defs => Map.new(~w(x y z), &{&1, random(2, defs)})
    })
  end

  defp random(0, defs) do
    Enum.random([
      %{"type" => "integer"},
      %{"type" => "string"},
      %{"const" => "a"},
      %{"minimum" => 1},
      false,
      ref(defs),
      ref(defs),
      ref(defs)
    ])
  end

  defp random(n, defs) do
    for _ <- 1..Enum.random(1..3), reduce: %{} do
      schema -> Map.merge(schema, random_keyword(n - 1, defs))
    end
  end

  defp random_keyword(n, defs) do
    sub = fn -> random(n, defs) end

    case Enum.random(
           ~w(ref any one all not if props add items names type unevaluated contains pattern)
         ) do
      "ref" -> ref(defs)
      "any" -> %{"anyOf" => [sub.(), sub.()]}
      "one" -> %{"oneOf" => [sub.(), sub.()]}
      "all" -> %{"allOf" => [sub.(), sub.()]}
      "not" -> %{"not" => sub.()}
      "if" -> %{"if" => sub.(), "then" => sub.(), "else" => sub.()}
      "props" -> %{"properties" => %{"a" => sub.(), "b" => sub.()}}
      "add" -> %{"additionalProperties" => sub.()}
      "items" -> %{"items" => sub.()}
      "names" -> %{"propertyNames" => sub.()}
      "type" -> %{"type" => Enum.random(~w(object array string integer))}
      "unevaluated" -> %{"unevaluatedProperties" => random(0, defs)}
      "pattern" -> %{"patternProperties" => %{"a|b" => sub.()}}
      "contains" -> %{"contains" => sub.()}
    end
  end

  defp ref(defs), do: %{"$ref" => "#/#{defs}/#{Enum.random(~w(x y z))}"}

  defp random_value(0), do: Enum.random([1, 0, "a", "b", nil, %{"a" => "a"}])

  defp random_value(n) do
    case Enum.random(1..4) do
      1 -> %{"a" => random_value(n - 1)}
      2 -> %{"a" => random_value(n - 1), "b" => random_value(n - 1), "c" => random_value(0)}
      3 -> [random_value(n - 1), random_value(n - 1)]
      4 -> random_value(0)
    end
  end
end
