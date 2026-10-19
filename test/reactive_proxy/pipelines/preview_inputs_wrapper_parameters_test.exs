defmodule ReactiveProxy.Pipelines.PreviewInputsWrapperParametersTest do
  @moduledoc """
  `PreviewInputs` and `VarRefs` with the values the pipelines inside a
  wrapper wrote to its wrapper parameters (spec 059 FR-027, Q10), held in
  the variables under `Location.wrapper_key/0`: never listed or read as a
  variable; in the inner group one input per value, `wrapper.<name>`, put
  back under the key by `values/2`, an edit included.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.PreviewInputs
  alias ReactiveProxy.Pipelines.VarRefs
  alias ReactiveProxy.Plugins.Location

  @key Location.wrapper_key()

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

  test "the inner group lists each written value as wrapper.<name>" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert Enum.map(inputs.inner, & &1.name) == ["visit", "wrapper.health", "wrapper.region"]
    refute Enum.any?(inputs.inner ++ inputs.start, &(&1.name == @key))

    assert %{wrapper: "region", value: %{"name" => "eu"}, state: :ok} =
             Enum.find(inputs.inner, &(&1.name == "wrapper.region"))
  end

  test "an outer pipeline's wrapper parameter values are not inputs at the start" do
    executions = [
      execution("outer", 0, [step("before/0", %{"a" => 1, @key => %{"x" => 1}})], 10),
      execution("own", 1, [], 50)
    ]

    inputs = PreviewInputs.of_executions(executions, "own", 50)
    assert Enum.map(inputs.start, & &1.name) == ["a"]
  end

  test "values/2 puts them back under the key, an edit by its wrapper.<name> too" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert PreviewInputs.values(inputs).inner == %{
             "visit" => "v-1",
             @key => %{"health" => "up", "region" => %{"name" => "eu"}}
           }

    edited =
      PreviewInputs.values(inputs, %{inner: %{"wrapper.health" => "down", "visit" => "v-2"}})

    assert edited.inner == %{
             "visit" => "v-2",
             @key => %{"health" => "down", "region" => %{"name" => "eu"}}
           }
  end

  test "wrapper parameter values cut short together are one input, not put in" do
    executions = [
      execution("own", 0, [], 50),
      execution("inner", 1, [step("before/0", %{@key => %{"$cut" => true, "bytes" => 9}})], 100)
    ]

    inputs =
      executions |> PreviewInputs.of_executions("own", 50) |> PreviewInputs.with_states(nil)

    assert [%{name: "wrapper", state: :cut}] = inputs.inner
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
