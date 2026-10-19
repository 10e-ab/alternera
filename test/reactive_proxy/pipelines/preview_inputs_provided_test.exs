defmodule ReactiveProxy.Pipelines.PreviewInputsProvidedTest do
  @moduledoc """
  `PreviewInputs` and `VarRefs` with the values the pipelines inside a
  wrapper provided (spec 059 FR-027), held in the variables under
  `Location.provided_key/0`: never listed or read as a variable; in the
  inner group one input per value, `provided.<name>`, put back under the
  key by `values/2`, an edit included.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.PreviewInputs
  alias ReactiveProxy.Pipelines.VarRefs
  alias ReactiveProxy.Plugins.Location

  @key Location.provided_key()

  defp execution(pipeline_id, order, steps, priority) do
    %{
      pipeline_id: pipeline_id,
      pipeline: %{priority: priority},
      summary: %{"pipeline_order" => order, "steps" => steps}
    }
  end

  defp step(path, vars), do: %{"path" => path, "outcome" => "applied", "vars" => vars}

  defp cascade do
    [
      execution("own", 0, [], 50),
      execution(
        "inner",
        1,
        [
          step("before/0", %{"visit" => "v-1", @key => %{"health" => "up"}}),
          step("before/1", %{
            "visit" => "v-1",
            @key => %{"health" => "up", "region" => %{"name" => "eu"}}
          })
        ],
        100
      )
    ]
  end

  test "the inner group lists each provided value as provided.<name>" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert Enum.map(inputs.inner, & &1.name) == ["visit", "provided.health", "provided.region"]
    refute Enum.any?(inputs.inner ++ inputs.start, &(&1.name == @key))

    assert %{provided: "region", value: %{"name" => "eu"}, state: :ok} =
             Enum.find(inputs.inner, &(&1.name == "provided.region"))
  end

  test "an outer pipeline's provided values are not inputs at the start" do
    executions = [
      execution("outer", 0, [step("before/0", %{"a" => 1, @key => %{"x" => 1}})], 10),
      execution("own", 1, [], 50)
    ]

    inputs = PreviewInputs.of_executions(executions, "own", 50)
    assert Enum.map(inputs.start, & &1.name) == ["a"]
  end

  test "values/2 puts them back under the key, an edit by its provided.<name> too" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert PreviewInputs.values(inputs).inner == %{
             "visit" => "v-1",
             @key => %{"health" => "up", "region" => %{"name" => "eu"}}
           }

    edited =
      PreviewInputs.values(inputs, %{inner: %{"provided.health" => "down", "visit" => "v-2"}})

    assert edited.inner == %{
             "visit" => "v-2",
             @key => %{"health" => "down", "region" => %{"name" => "eu"}}
           }
  end

  test "provided values cut short together are one input, not put in" do
    executions = [
      execution("own", 0, [], 50),
      execution("inner", 1, [step("before/0", %{@key => %{"$cut" => true, "bytes" => 9}})], 100)
    ]

    inputs =
      executions |> PreviewInputs.of_executions("own", 50) |> PreviewInputs.with_states(nil)

    assert [%{name: "provided", state: :cut}] = inputs.inner
    assert PreviewInputs.values(inputs).inner == %{}
  end

  test "VarRefs never names the reserved key as a variable" do
    sections = %{
      "after" => [
        %{
          "id" => "s",
          "plugin" => "script",
          "settings" => %{
            "language" => "lua",
            "source" => ~s(return vars["#{@key}"] or vars.visit),
            "target" => %{"in" => "vars", "name" => @key}
          }
        }
      ]
    }

    assert VarRefs.reads(sections) == ["visit"]
    assert VarRefs.writes(sections) == []
  end
end
