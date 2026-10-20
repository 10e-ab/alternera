defmodule ReactiveProxy.Pipelines.PreviewInputsWrapperParametersTest do
  @moduledoc """
  `PreviewInputs` and `VarRefs` with the values the pipelines inside a
  wrapper wrote to its inner parameters (spec 059 FR-027, Q10), held in
  the variables under `Location.outer_key/0`: never listed or read as a
  variable; in the inner group one input per value, `wrapper.<name>`, put
  back under the key by `values/2`, an edit included.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Pipelines.PreviewInputs
  alias ReactiveProxy.Pipelines.VarRefs
  alias ReactiveProxy.Plugins.Location

  @key Location.outer_key()

  defp execution(pipeline_id, order, steps, priority) do
    %{
      pipeline_id: pipeline_id,
      pipeline: %{priority: priority, name: "#{pipeline_id} pipeline"},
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

    assert Enum.map(inputs.inner, & &1.name) == ["visit", "outer.health", "outer.region"]
    refute Enum.any?(inputs.inner ++ inputs.start, &(&1.name == @key))

    assert %{outer: "region", value: %{"name" => "eu"}, state: :ok} =
             Enum.find(inputs.inner, &(&1.name == "outer.region"))
  end

  test "an outer pipeline's inner parameter values are not inputs at the start" do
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
      PreviewInputs.values(inputs, %{inner: %{"outer.health" => "down", "visit" => "v-2"}})

    assert edited.inner == %{
             "visit" => "v-2",
             @key => %{"health" => "down", "region" => %{"name" => "eu"}}
           }
  end

  test "inner parameter values cut short together are one input, not put in" do
    executions = [
      execution("own", 0, [], 50),
      execution("inner", 1, [step("before/0", %{@key => %{"$cut" => true, "bytes" => 9}})], 100)
    ]

    inputs =
      executions |> PreviewInputs.of_executions("own", 50) |> PreviewInputs.with_states(nil)

    assert [%{name: "outer", state: :cut}] = inputs.inner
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

  test "final is the last snapshot the recording holds, wrapper values by name" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert Enum.map(inputs.final, &{&1.name, &1.value}) == [
             {"visit", "v-1"},
             {"outer.health", "up"},
             {"outer.region", %{"name" => "eu"}}
           ]

    # Never put in.
    refute Map.has_key?(PreviewInputs.values(inputs), :final)
  end

  test "marks are the header marks the recorded steps' summaries hold" do
    executions = [
      execution("own", 0, [], 50),
      execution(
        "inner",
        1,
        [
          Map.put(step("before/0", %{"auth" => "Bearer t"}), "summary", %{
            "header_vars" => %{"auth" => "authorization"}
          })
        ],
        100
      )
    ]

    assert PreviewInputs.of_executions(executions, "own", 50).marks == %{
             "auth" => "authorization"
           }
  end

  test "each input names the pipeline whose write it ended with" do
    inputs = PreviewInputs.of_executions(cascade(), "own", 50)

    assert Enum.map(inputs.inner, &{&1.name, &1.by}) == [
             {"visit", "inner pipeline"},
             {"outer.health", "inner pipeline"},
             {"outer.region", "inner pipeline"}
           ]
  end

  test "way_in is the outer pipelines' recorded request side, outermost first" do
    executions = [
      execution(
        "outermost",
        0,
        [step("before/0", %{"a" => 1}), step("after/0", %{"a" => 2})],
        10
      ),
      execution("outer", 1, [step("before/0", %{"b" => 1})], 20),
      execution("own", 2, [], 50),
      execution("inner", 3, [step("before/0", %{"c" => 1})], 100)
    ]

    assert [
             %{id: "outermost", name: "outermost pipeline", steps: [%{"path" => "before/0"}]},
             %{id: "outer", steps: [%{"path" => "before/0"}]}
           ] = PreviewInputs.of_executions(executions, "own", 50).way_in
  end
end
