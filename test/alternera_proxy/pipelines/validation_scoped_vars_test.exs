defmodule AlterneraProxy.Pipelines.ValidationScopedVarsTest do
  @moduledoc """
  The save refuses a step that reads a variable no step of its pipeline
  writes (spec 063 S3, contract V2): a pipeline's variables are its own,
  so the read would read nothing. A variable written anywhere in the
  pipeline (After included) may be read anywhere in it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.FlowCheck
  alias AlterneraProxy.Pipelines.Validation

  setup do
    {:ok, tenant_id: AlterneraProxy.TestHelpers.create_tenant().id}
  end

  defp write(id, name),
    do: %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => ~s|return "v"|,
        "target" => %{"in" => "vars", "name" => name}
      }
    }

  defp respond(id, body),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => body}}

  defp attrs(extra),
    do:
      Map.merge(
        %{
          name: "scoped",
          host_pattern: "scoped.example.com",
          conditions: [],
          before: [],
          after: []
        },
        extra
      )

  test "a read of a variable no step writes is refused, naming it (V2)", %{tenant_id: t} do
    result =
      Validation.validate(attrs(%{implementation: [respond("answer", "${var.ctx}")]}),
        tenant_id: t
      )

    refute result.valid

    assert Enum.any?(
             result.errors,
             &(&1.section == "implementation" and &1.node == "answer" and
                 &1.message =~ "reads variable ctx, which no step of this pipeline writes" and
                 &1.message =~ "use context or a parameter")
           )
  end

  test "a read in Lua and a var condition count; a Lua comment does not", %{tenant_id: t} do
    lua = %{
      "id" => "lua",
      "plugin" => "script",
      "settings" => %{"language" => "lua", "source" => "-- vars.fine\nreturn vars.missing"}
    }

    result =
      Validation.validate(attrs(%{implementation: [lua, respond("answer", "x")]}), tenant_id: t)

    refute result.valid
    assert Enum.any?(result.errors, &(&1.message =~ "reads variable missing"))
    refute Enum.any?(result.errors, &(&1.message =~ "reads variable fine"))
  end

  test "an element that is not a node reads nothing; it does not raise" do
    assert FlowCheck.var_ref_errors(%{"before" => [nil, "x"]}) == []
  end

  test "an atom-keyed choice reports a nested read once, at the step" do
    choice = %{
      type: :choice,
      id: "pick",
      branches: [%{when: [], steps: [respond("inner", "${var.ghost}")]}]
    }

    assert [{:before, message}] =
             FlowCheck.var_ref_errors(%{before: [choice]})

    assert message =~ "step inner: reads variable ghost"
  end

  test "a variable written in After may be read in Before: one pipeline (V1)", %{tenant_id: t} do
    result =
      Validation.validate(
        attrs(%{
          before: [respond("early", "${var.later}")],
          implementation: [%{"id" => "next", "plugin" => "continue"}],
          after: [write("set-later", "later")]
        }),
        tenant_id: t
      )

    assert %{valid: true} = result
  end
end
