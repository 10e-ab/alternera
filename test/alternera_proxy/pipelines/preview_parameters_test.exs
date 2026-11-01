defmodule AlterneraProxy.Pipelines.PreviewParametersTest do
  @moduledoc """
  The preview of a pipeline another calls (spec 059 FR-009, part 3): a
  field per parameter, started from what a recorded call passed when the
  exchange holds one, else the default; for a pipeline that declares
  nothing, a text field per input its steps read. `Preview.run/3` takes
  the values as `:inputs`' `call` and binds them as a call does
  (`Declarations.bind/3`): defaults filled, values converted, and a
  missing required one fails as `input_error`. The preview runs it as a
  Call runs it, so its result is what a caller gets (a Return's value)
  and the steps listed are its own.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview
  alias AlterneraProxy.Pipelines.PreviewInputs

  @tenant "00000000-0000-0000-0000-000000000000"

  @parameters [
    %{"name" => "name", "required" => true, "type" => "text", "description" => "who"},
    %{"name" => "lang", "required" => false, "type" => "text", "default" => "en"},
    %{"name" => "limit", "required" => false, "type" => "number"}
  ]

  defp greeting(parameters \\ @parameters) do
    %{
      id: "greeting",
      name: "greeting",
      tenant_id: @tenant,
      host_pattern: "callee.invalid",
      conditions: [],
      parameters: parameters,
      before: [],
      implementation: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "Hello ${input.name} ${input.lang}"}
        }
      ],
      after: [],
      on_error: []
    }
  end

  # A caller's execution whose Call step passed `inputs` to `callee`,
  # nested inside a Try to show the search goes into containers and calls.
  defp execution(callee, inputs) do
    call = %{
      "path" => "before/0/try/0",
      "plugin" => "call",
      "outcome" => "called",
      "summary" => %{"pipeline_id" => callee, "pipeline_name" => "greeting"},
      "inputs" => inputs
    }

    %{
      pipeline_id: "caller",
      pipeline: %{priority: 10},
      summary: %{
        "pipeline_order" => 0,
        "steps" => [%{"path" => "before/0", "type" => "try", "outcome" => "applied"}, call]
      }
    }
  end

  defp fields(list), do: Enum.map(list, &{&1.name, &1.value, &1.source})

  describe "PreviewInputs.parameters/2" do
    test "from a recorded call, in declared order" do
      fields =
        PreviewInputs.parameters(greeting(), [
          execution("greeting", %{"name" => "ada", "lang" => "sv"})
        ])

      assert fields(fields) == [
               {"name", "ada", :recorded},
               {"lang", "sv", :recorded},
               {"limit", nil, :none}
             ]

      assert [%{required?: true, type: "text", description: "who"} | _] = fields
    end

    test "a For each's shared inputs are not a call's" do
      loop = %{
        "path" => "before/1",
        "plugin" => "for_each",
        "outcome" => "called",
        "summary" => %{"pipeline_id" => "greeting", "items" => 0},
        "inputs" => %{"lang" => "shared"}
      }

      called = execution("greeting", %{"name" => "ada", "lang" => "sv"})
      both = update_in(called, [:summary, "steps"], &(&1 ++ [loop]))

      assert [{"name", "ada", :recorded}, {"lang", "sv", :recorded} | _] =
               fields(PreviewInputs.parameters(greeting(), [both]))

      alone = put_in(called, [:summary, "steps"], [loop])

      assert [{"name", nil, :none}, {"lang", "en", :default} | _] =
               fields(PreviewInputs.parameters(greeting(), [alone]))

      iteration = %{
        "plugin" => "for_each",
        "summary" => %{"pipeline_id" => "greeting", "item" => 0},
        "inputs" => %{"name" => "element"}
      }

      with_iteration =
        put_in(called, [:summary, "steps"], [Map.put(loop, "calls", [iteration])])

      assert [{"name", "element", :recorded} | _] =
               fields(PreviewInputs.parameters(greeting(), [with_iteration]))
    end

    test "without a recorded call, the defaults" do
      assert fields(PreviewInputs.parameters(greeting(), [])) == [
               {"name", nil, :none},
               {"lang", "en", :default},
               {"limit", nil, :none}
             ]
    end

    test "a call to another pipeline does not count" do
      fields = PreviewInputs.parameters(greeting(), [execution("other", %{"name" => "bob"})])
      assert {"name", nil, :none} in fields(fields)
    end

    test "a recorded value the record cut short is marked and not used: the default applies" do
      cut = %{"$cut" => true, "bytes" => 99_999, "head" => "ada…"}

      fields =
        greeting()
        |> PreviewInputs.parameters([execution("greeting", %{"name" => cut, "lang" => "sv"})])
        |> PreviewInputs.with_parameter_states(nil)

      assert fields(fields) == [
               {"name", nil, :cut},
               {"lang", "sv", :recorded},
               {"limit", nil, :none}
             ]
    end

    test "a pipeline that declares nothing: a text field per input its steps read" do
      fields =
        PreviewInputs.parameters(greeting([]), [execution("greeting", %{"name" => "ada"})])

      assert fields(fields) == [{"lang", nil, :none}, {"name", "ada", :recorded}]
      assert Enum.all?(fields, &(&1.type == "text" and &1.required? == false))
    end
  end

  describe "Preview.run/3 with :inputs' call" do
    defp exchange do
      %{
        id: "019a0000-0000-7000-8000-000000000001",
        tenant_id: @tenant,
        method: "GET",
        url: "https://callee.invalid/",
        request_headers: %{},
        status_code: 200,
        response_headers: %{},
        response_text_body: ""
      }
    end

    defp run(pipeline, call),
      do:
        Preview.run(pipeline, exchange(),
          body_transformations_enabled: true,
          body_cap: 10_000,
          inputs: %{start: %{}, inner: %{}, call: call}
        )

    test "the steps read the values, the defaults filled" do
      result = run(greeting(), %{"name" => "ada"})

      assert inspect(result) =~ "Hello ada en"
    end

    test "the result is what the caller gets: a Return's value, no no_response" do
      callee =
        greeting()
        |> Map.put(:implementation, [
          %{
            "id" => "hej",
            "plugin" => "return",
            "settings" => %{"value" => "Hej ${input.name}!"}
          }
        ])

      result = run(callee, %{"name" => "ada"})

      text = inspect(result)
      assert text =~ "Hej ada!"
      refute text =~ "no_response"
    end

    test "the step list is the called pipeline's own steps" do
      result = run(greeting(), %{"name" => "ada"})

      assert [%{id: "answer"}] = result.request_outcomes
    end

    test "a missing required one fails as a call would, with input_error" do
      result = run(greeting(), %{})

      text = inspect(result)
      assert text =~ "input_error"
      assert text =~ "name is required by greeting"
      refute text =~ "Hello"
    end

    test "a value that does not convert fails likewise" do
      result = run(greeting(), %{"name" => "ada", "limit" => "many"})

      assert inspect(result) =~ "limit must be a number"
    end
  end
end
