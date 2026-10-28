defmodule AlterneraProxy.Pipelines.FlowCheckCallInputsTest do
  @moduledoc """
  The save-time rules for Call inputs, `input` and Return (spec 056 S4,
  `contracts/call-inputs-return.md` cases 6 and 10, and the warning for an
  input no caller passes):

    * a Call's `inputs` are named, each a `value` template or a `from`
      location, names unique;
    * the `input` location is read-only; `${input.<name>}` and the `input`
      condition are accepted;
    * a caller cannot read a step of its callee (case 6);
    * Return in a pipeline no other pipeline calls is accepted with a
      warning (case 10);
    * a callee that reads an input its callers do not pass is accepted
      with a warning.

  The tasks name this file `sections_check_call_inputs_test.exs`; the
  module is `Pipelines.FlowCheck` since S1. The warnings that need the
  tenant's other pipelines come from the save (`Pipelines.Validation`).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "plugin" => "continue"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp check(sections), do: FlowCheck.check(sections, %{}, [])

  defp messages({:error, errors}), do: Enum.map(errors, &elem(&1, 1))
  defp messages({:ok, _}), do: []

  defp call(id, callee, inputs),
    do: %{
      "id" => id,
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee, "inputs" => inputs, "targets" => []}
    }

  defp copy(id, source, target),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{"source" => source, "target" => target}
    }

  defp header(name), do: %{"in" => "request_headers", "name" => name}
  defp input(name), do: %{"in" => "input", "name" => name}

  defp return_value(template),
    do: %{"id" => "return", "plugin" => "return", "settings" => %{"value" => template}}

  describe "Call inputs" do
    test "a value template and a from location are accepted" do
      assert {:ok, _} =
               check(%{
                 before: [
                   call("get", "p", [
                     %{"name" => "item_number", "value" => "${path}"},
                     %{"name" => "who", "from" => header("X-User")}
                   ])
                 ],
                 implementation: [@continue]
               })
    end

    test "an input without a name, with both value and from, or named twice is refused" do
      for inputs <- [
            [%{"value" => "x"}],
            [%{"name" => "a", "value" => "x", "from" => header("X-A")}],
            [%{"name" => "a"}],
            [%{"name" => "a", "value" => "x"}, %{"name" => "a", "value" => "y"}],
            [%{"name" => "a", "from" => %{"in" => "nowhere"}}]
          ] do
        assert [_ | _] =
                 messages(
                   check(%{before: [call("get", "p", inputs)], implementation: [@continue]})
                 ),
               "accepted #{inspect(inputs)}"
      end
    end
  end

  describe "the input location, template and condition" do
    test "input is a source" do
      assert {:ok, _} =
               check(%{
                 before: [copy("c", input("item_number"), header("X-Item"))],
                 implementation: [@continue]
               })
    end

    test "input is read-only: refused as a target" do
      assert [message] =
               messages(
                 check(%{
                   before: [copy("c", header("X-Item"), input("item_number"))],
                   implementation: [@continue]
                 })
               )

      assert message =~ "input"
    end

    test "${input.<name>} in a template and the input condition are accepted" do
      choice = %{
        "id" => "skip-packages",
        "type" => "choice",
        "branches" => [
          %{
            "when" => [
              %{
                "type" => "input",
                "name" => "skip_package_parts",
                "operator" => "equals",
                "value" => "true"
              }
            ],
            "steps" => [return_value("skipped ${input.item_number}")]
          }
        ],
        "otherwise" => []
      }

      assert {:ok, _} = check(%{before: [choice], implementation: [@continue]})
    end
  end

  describe "case 6: the caller cannot read the callee's steps" do
    test "a steps reference to a step of the callee is an unknown step", %{tenant_id: t} do
      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "erp get item",
          host_pattern: "callee.example.com",
          before: [],
          implementation: [return_value("part")],
          after: []
        })

      result =
        Validation.validate(
          %{
            name: "caller",
            host_pattern: "api.example.com",
            implementation: [
              call("get", callee.id, []),
              copy(
                "read",
                %{"in" => "steps", "id" => "return", "output" => "body"},
                %{"in" => "response_body"}
              )
            ]
          },
          tenant_id: t
        )

      refute result.valid
      assert Enum.any?(result.errors, &(&1.message =~ "return"))
    end
  end

  describe "case 10: Return in a pipeline that is not called" do
    test "is accepted with a warning", %{tenant_id: t} do
      result =
        Validation.validate(
          %{
            name: "uncalled",
            host_pattern: "api.example.com",
            before: [return_value("x")],
            implementation: [@continue]
          },
          tenant_id: t
        )

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "Return"))
    end

    test "has no such warning once another pipeline calls it", %{tenant_id: t} do
      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "callee",
          host_pattern: "callee.example.com",
          before: [],
          implementation: [@continue],
          after: []
        })

      insert_pipeline(%{
        tenant_id: t,
        name: "caller",
        host_pattern: "api.example.com",
        before: [call("get", callee.id, [])],
        implementation: [@continue],
        after: []
      })

      result =
        Validation.validate(%{before: [return_value("x")]}, tenant_id: t, pipeline: callee)

      assert result.valid
      refute Enum.any?(result.warnings, &(&1 =~ "Return"))
    end
  end

  describe "an input no caller passes" do
    test "the callee's save warns, naming the input", %{tenant_id: t} do
      callee =
        insert_pipeline(%{
          tenant_id: t,
          name: "callee",
          host_pattern: "callee.example.com",
          before: [],
          implementation: [@continue],
          after: []
        })

      insert_pipeline(%{
        tenant_id: t,
        name: "caller",
        host_pattern: "api.example.com",
        before: [call("get", callee.id, [%{"name" => "item_number", "value" => "AB-12"}])],
        implementation: [@continue],
        after: []
      })

      result =
        Validation.validate(
          %{
            before: [
              copy("a", input("item_number"), header("X-Item")),
              copy("b", input("skip_package_parts"), header("X-Skip"))
            ]
          },
          tenant_id: t,
          pipeline: callee
        )

      assert result.valid
      assert Enum.any?(result.warnings, &(&1 =~ "skip_package_parts"))
      refute Enum.any?(result.warnings, &(&1 =~ "item_number"))
    end
  end
end
