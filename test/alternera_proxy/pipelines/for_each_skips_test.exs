defmodule AlterneraProxy.Pipelines.ForEachSkipsTest do
  @moduledoc """
  A For each runs its callee in one phase: saving the loop names the callee
  steps that phase will not run, and only those.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Changes.ValidateSections
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "plugin" => "continue"}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    {:ok, tenant_id: tenant.id}
  end

  defp loop(callee, each),
    do: %{
      "id" => "loop",
      "plugin" => "for_each",
      "settings" => %{
        "pipeline_id" => callee,
        "each" => each,
        "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
      }
    }

  defp set(id),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "input", "name" => "item"},
        "target" => %{"in" => "request_headers", "name" => "X-#{id}"}
      }
    }

  defp to_var(id),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "input", "name" => "item"},
        "target" => %{"in" => "vars", "name" => id}
      }
    }

  defp body(id),
    do: %{
      "id" => id,
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "request_body", "path" => "$.a"},
        "target" => %{"in" => "request_headers", "name" => "X-#{id}"}
      }
    }

  defp returns,
    do: %{"id" => "done", "plugin" => "return", "settings" => %{"value" => "${input.item}"}}

  defp callee(t, steps, name \\ "example · item"),
    do:
      insert_pipeline(%{
        tenant_id: t,
        name: name,
        host_pattern: "callee.example.com",
        before: steps,
        implementation: [@continue],
        after: []
      })

  defp save(t, step, opts \\ []) do
    Validation.validate(
      %{name: "example · loop", host_pattern: "api.example.com", implementation: [@continue]}
      |> Map.put(:before, [to_var("list"), step]),
      [tenant_id: t] ++ opts
    )
  end

  defp skip_warnings(result), do: Enum.filter(result.warnings, &(&1 =~ "For each"))

  @var %{"in" => "vars", "name" => "list"}
  @body %{"in" => "request_body", "path" => "$.items"}

  test "a loop over a variable warns about a callee step of the body", %{tenant_id: t} do
    pipeline = callee(t, [body("read-body"), set("head"), returns()])

    result = save(t, loop(pipeline.id, @var))

    assert result.valid

    assert [warning] = skip_warnings(result)
    assert warning =~ "before step loop"
    assert warning =~ "example · item"
    assert warning =~ "request head phase"
    assert warning =~ "read-body"
    refute warning =~ "done"
    refute warning =~ ~r/\bhead,/
  end

  test "a loop over the body warns about a callee step of the head", %{tenant_id: t} do
    pipeline = callee(t, [set("head"), body("read-body"), returns()])

    assert [warning] = t |> save(loop(pipeline.id, @body)) |> skip_warnings()
    assert warning =~ "request body phase"
    assert warning =~ "steps head do not run"
  end

  describe "a Respond that answers before a loop over the body" do
    defp respond(body \\ "${var.out}"),
      do: %{
        "id" => "answer",
        "plugin" => "respond",
        "settings" => %{"status" => 200, "body" => body}
      }

    defp answered(t, step, implementation) do
      %{
        name: "example · loop",
        host_pattern: "api.example.com",
        before: [step],
        implementation: implementation
      }
      |> Validation.validate(tenant_id: t)
      |> skip_warnings()
    end

    defp inline(each),
      do: %{
        "id" => "loop",
        "plugin" => "for_each",
        "settings" => %{
          "inline" => true,
          "each" => each,
          "targets" => [%{"output" => "body", "to" => %{"in" => "vars", "name" => "out"}}]
        },
        "steps" => [returns()]
      }

    # The sections of a side run as one list: a Respond of the
    # Implementation waits for a Before step of the body, so only a
    # Respond ahead of the loop answers before it.
    test "warns that the loop does not run", %{tenant_id: t} do
      assert [warning] =
               %{
                 name: "example · loop",
                 host_pattern: "api.example.com",
                 before: [respond("done"), inline(@body)],
                 implementation: [@continue]
               }
               |> Validation.validate(tenant_id: t)
               |> skip_warnings()

      assert warning =~ "before step loop"
      assert warning =~ "Respond step answer"
      assert warning =~ "the loop does not run"
    end

    test "not for a Respond of the Implementation, which waits for the loop", %{tenant_id: t} do
      assert [] = answered(t, inline(@body), [respond()])
      assert [] = answered(t, inline(@body), [respond("done")])
    end

    test "not for a loop in the head phase", %{tenant_id: t} do
      each = %{"in" => "request_headers", "name" => "X-List"}

      assert [] = answered(t, inline(each), [respond()])
    end

    test "not for a Respond that reads the body", %{tenant_id: t} do
      assert [] = answered(t, inline(@body), [respond(%{"in" => "request_body"})])
    end

    test "not for a disabled Respond", %{tenant_id: t} do
      assert [] = answered(t, inline(@body), [Map.put(respond(), "enabled", false), @continue])
    end

    test "not when the exchange goes upstream", %{tenant_id: t} do
      assert [] = answered(t, inline(@body), [@continue])
    end
  end

  test "phase-free steps are not named", %{tenant_id: t} do
    pipeline = callee(t, [to_var("note"), returns()])

    assert [] = t |> save(loop(pipeline.id, @body)) |> skip_warnings()
    assert [] = t |> save(loop(pipeline.id, @var)) |> skip_warnings()
  end

  test "a disabled callee step is not named", %{tenant_id: t} do
    pipeline = callee(t, [Map.put(set("head"), "enabled", false), returns()])

    assert [] = t |> save(loop(pipeline.id, @body)) |> skip_warnings()
  end

  test "a step inside a container is named", %{tenant_id: t} do
    wrapped = %{
      "type" => "try",
      "id" => "guard",
      "steps" => [set("deep")],
      "catches" => [
        %{"errors" => ["timeout"], "steps" => [to_var("caught")], "then" => "continue"}
      ]
    }

    pipeline = callee(t, [wrapped, returns()])

    assert [warning] = t |> save(loop(pipeline.id, @body)) |> skip_warnings()
    assert warning =~ "deep"
  end

  test "an import is not checked", %{tenant_id: t} do
    pipeline = callee(t, [set("head"), returns()])

    changeset =
      Ash.Changeset.for_create(
        Pipeline,
        :create,
        %{
          tenant_id: t,
          name: "example · imported",
          host_pattern: "api.example.com",
          before: [loop(pipeline.id, @body)],
          implementation: [@continue]
        },
        context: ValidateSections.import_context(),
        authorize?: false,
        tenant: t
      )

    assert changeset.errors == []

    assert [] =
             skip_warnings(%{
               warnings: Map.get(changeset.context, ValidateSections.warnings_key(), [])
             })
  end

  test "a Call is not checked", %{tenant_id: t} do
    pipeline = callee(t, [body("read-body"), returns()])

    call = %{
      "id" => "once",
      "plugin" => "call",
      "settings" => %{"pipeline_id" => pipeline.id, "inputs" => [], "targets" => []}
    }

    assert [] = t |> save(call) |> skip_warnings()
  end
end
