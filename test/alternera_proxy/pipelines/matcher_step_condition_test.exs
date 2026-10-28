defmodule AlterneraProxy.Pipelines.MatcherStepConditionTest do
  @moduledoc """
  The `step` node condition (spec 056 S2, `contracts/step-outputs.md`
  case 2, research R4): a Choice branch or a catch reads an earlier step's
  output (`id`, `output`, an optional `key` or `path`) with the operators a
  `var` condition takes. The subject's `steps` is the current scope's
  outputs; a step that did not run reads as absent.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Matcher
  alias AlterneraProxy.Pipelines.Runner

  @steps %{
    "tech-class" => %{
      "body" => ~s({"value":[],"name":"Gear","count":3}),
      "status" => 200,
      "headers" => %{"content-type" => "application/json"}
    },
    "check" => %{"outputs" => %{"ids" => [1, 2]}}
  }

  defp holds?(condition, steps \\ @steps),
    do: Matcher.node_matches?([condition], %{vars: %{}, steps: steps})

  defp step(extra), do: Map.merge(%{"type" => "step", "id" => "tech-class"}, extra)

  test "step is a node condition type" do
    assert "step" in Matcher.node_condition_types()
  end

  test "equals and not_equals, on a whole output and a path into a body" do
    assert holds?(step(%{"output" => "status", "operator" => "equals", "value" => "200"}))
    assert holds?(step(%{"output" => "status", "operator" => "equals", "value" => 200}))
    refute holds?(step(%{"output" => "status", "operator" => "equals", "value" => "404"}))
    assert holds?(step(%{"output" => "status", "operator" => "not_equals", "value" => "404"}))

    assert holds?(
             step(%{
               "output" => "body",
               "path" => "name",
               "operator" => "equals",
               "value" => "Gear"
             })
           )

    assert holds?(
             step(%{"output" => "body", "path" => "count", "operator" => "equals", "value" => 3})
           )
  end

  test "exists" do
    assert holds?(step(%{"output" => "body", "path" => "value", "operator" => "exists"}))
    refute holds?(step(%{"output" => "body", "path" => "nope", "operator" => "exists"}))
  end

  test "contains and regex" do
    assert holds?(
             step(%{
               "output" => "headers",
               "key" => "content-type",
               "operator" => "contains",
               "value" => "json"
             })
           )

    assert holds?(
             step(%{
               "output" => "body",
               "path" => "name",
               "operator" => "regex",
               "value" => "^Ge"
             })
           )

    refute holds?(
             step(%{"output" => "body", "path" => "name", "operator" => "regex", "value" => "^x"})
           )
  end

  test "a named output by its key, compared as its JSON" do
    assert holds?(%{
             "type" => "step",
             "id" => "check",
             "output" => "outputs",
             "key" => "ids",
             "operator" => "equals",
             "value" => "[1,2]"
           })
  end

  test "not_empty: an empty list, an empty string and a missing value are empty" do
    on_value = step(%{"output" => "body", "path" => "value", "operator" => "not_empty"})
    refute holds?(on_value)

    full = put_in(@steps, ["tech-class", "body"], ~s({"value":[{"No":"1"}]}))
    assert holds?(on_value, full)

    blank = put_in(@steps, ["tech-class", "body"], ~s({"value":""}))
    refute holds?(on_value, blank)

    refute holds?(step(%{"output" => "body", "path" => "nope", "operator" => "not_empty"}))
  end

  test "a step that did not run reads as absent" do
    ghost = %{"type" => "step", "id" => "ghost", "output" => "status"}

    refute holds?(Map.merge(ghost, %{"operator" => "exists"}))
    refute holds?(Map.merge(ghost, %{"operator" => "equals", "value" => "200"}))
    assert holds?(Map.merge(ghost, %{"operator" => "not_equals", "value" => "200"}))
    refute holds?(Map.merge(ghost, %{"operator" => "exists"}), %{})
    refute Matcher.node_matches?([Map.merge(ghost, %{"operator" => "exists"})], %{vars: %{}})
  end

  test "negate inverts it" do
    assert holds?(
             step(%{
               "output" => "body",
               "path" => "nope",
               "operator" => "exists",
               "negate" => true
             })
           )

    refute holds?(
             step(%{
               "output" => "body",
               "path" => "value",
               "operator" => "exists",
               "negate" => true
             })
           )
  end

  describe "case 2: a Choice on a step's body" do
    test "an empty value runs the otherwise branch" do
      produce = %{
        "id" => "tech-class",
        "plugin" => "script",
        "settings" => %{
          "language" => "lua",
          "source" => ~s|return {value = {}}|,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "tc"}}]
        }
      }

      mark = fn id, value ->
        %{
          "id" => id,
          "plugin" => "rewrite",
          "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-branch" => value}}]}
        }
      end

      choice = %{
        "id" => "pick",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [step(%{"output" => "body", "path" => "value", "operator" => "not_empty"})],
            "steps" => [mark.("has", "values")]
          }
        ],
        "otherwise" => [mark.("none", "otherwise")]
      }

      pipeline =
        %{id: "p", name: "p", tenant_id: "t"}
        |> Map.merge(
          Runner.prepare(
            %{flow: [produce, choice, %{"id" => "next", "plugin" => "continue"}]},
            %{tenant_id: "t", pipeline_id: "p"}
          )
        )

      {request, _applied, true} =
        Runner.cascade_step(pipeline, %{
          method: "GET",
          host: "h",
          url: "http://h/",
          path: "/",
          headers: %{}
        })

      assert request.headers["x-branch"] == "otherwise"
    end
  end
end
