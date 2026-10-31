defmodule AlterneraProxy.Mcp.PipelinesToolsParametersTest do
  @moduledoc """
  The MCP tools and declared parameters (spec 059 FR-040, FR-044):
  `create_pipeline` and `update_pipeline` take `parameters` and return the
  save's warnings; `validate_pipeline` returns the refusals keyed by
  section and node, naming the other pipeline by name and id;
  `get_pipeline` returns the parameters and, per caller, the Call steps
  and what each passes.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.TestHelpers

  @continue %{"id" => "next", "plugin" => "continue"}

  @parameters [
    %{"name" => "name", "required" => true, "description" => "the name to greet"},
    %{"name" => "lang", "default" => "en", "description" => "sv, de or en"}
  ]

  setup do
    tenant = TestHelpers.create_tenant()
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)
    {:ok, tenant: tenant, actor: actor}
  end

  defp run(action, args, ctx) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp read(name),
    do: %{
      "id" => "read-#{name}",
      "plugin" => "transform",
      "settings" => %{
        "source" => %{"in" => "input", "name" => name},
        "target" => %{"in" => "request_headers", "name" => "X-#{name}"}
      }
    }

  defp call(callee_id, names),
    do: %{
      "id" => "greet",
      "plugin" => "call",
      "settings" => %{
        "pipeline_id" => callee_id,
        "inputs" => Enum.map(names, &%{"name" => &1, "value" => "x"}),
        "targets" => []
      }
    }

  defp greeting(ctx) do
    {:ok, callee} =
      run(
        :create_pipeline,
        %{
          name: "example · greeting",
          host_pattern: "callee.example.com",
          parameters: @parameters,
          before: [read("name"), read("lang")],
          implementation: [@continue]
        },
        ctx
      )

    callee
  end

  test "create_pipeline stores the parameters and returns them", ctx do
    callee = greeting(ctx)

    assert [%{"name" => "name", "required" => true}, %{"name" => "lang", "default" => "en"}] =
             callee.parameters

    # Nothing calls it yet (056 S4's warning); every parameter is read.
    assert Enum.any?(callee.warnings, &(&1 =~ "no pipeline calls this one"))
    refute Enum.any?(callee.warnings, &(&1 =~ "no step reads"))
  end

  test "a private pipeline with no caller yet gets no warning about it", ctx do
    for {name, flow} <- [
          {"reads an input", %{before: [read("name")], implementation: []}},
          {"returns",
           %{implementation: [%{"plugin" => "return", "settings" => %{"value" => "1"}}]}},
          {"makes no response", %{before: [read("name")], implementation: [read("lang")]}}
        ] do
      {:ok, helper} =
        run(
          :create_pipeline,
          Map.merge(flow, %{name: "helper · #{name}", host_pattern: "*", private: true}),
          ctx
        )

      assert helper.private
      refute Enum.any?(helper.warnings, &(&1 =~ "no pipeline calls"))
      refute Enum.any?(helper.warnings, &(&1 =~ "no_response"))
    end
  end

  test "the same pipeline, not private, still gets both warnings", ctx do
    {:ok, helper} =
      run(
        :create_pipeline,
        %{name: "helper", host_pattern: "*", before: [read("name")], implementation: []},
        ctx
      )

    assert Enum.any?(helper.warnings, &(&1 =~ "no pipeline calls this one"))
    assert Enum.any?(helper.warnings, &(&1 =~ "no_response"))
  end

  test "a literal pipeline.call by name counts as a caller at the callee's next save", ctx do
    {:ok, helper} =
      run(
        :create_pipeline,
        %{
          name: "helper",
          host_pattern: "h.example.com",
          before: [read("name")],
          implementation: [@continue]
        },
        ctx
      )

    assert Enum.any?(helper.warnings, &(&1 =~ "no pipeline calls this one"))

    script = %{
      "plugin" => "script",
      "settings" => %{"source" => ~s|pipeline.call("helper", {name = "a"})\nreturn nil|}
    }

    {:ok, _caller} =
      run(
        :create_pipeline,
        %{
          name: "caller",
          host_pattern: "h.example.com",
          before: [script],
          implementation: [@continue]
        },
        ctx
      )

    {:ok, again} =
      run(:update_pipeline, %{pipeline_id: helper.id, before: [read("lang")]}, ctx)

    refute Enum.any?(again.warnings, &(&1 =~ "no pipeline calls"))
  end

  test "create_pipeline returns the save's warnings", ctx do
    callee = greeting(ctx)

    {:ok, caller} =
      run(
        :create_pipeline,
        %{
          name: "example · hello",
          host_pattern: "api.example.com",
          before: [call(callee.id, ["lang"])],
          implementation: [@continue]
        },
        ctx
      )

    assert Enum.any?(caller.warnings, &(&1 =~ "name is required by example · greeting"))
  end

  test "validate_pipeline names the callee by name and id for an undeclared name", ctx do
    callee = greeting(ctx)

    {:ok, result} =
      run(
        :validate_pipeline,
        %{
          name: "example · hello",
          host_pattern: "api.example.com",
          before: [call(callee.id, ["name", "nmae"])],
          implementation: [@continue]
        },
        ctx
      )

    refute result.valid
    assert [error] = result.errors
    assert error.section == "before"
    assert error.node == "greet"
    assert error.message =~ "example · greeting (#{callee.id}) takes no parameter nmae"
  end

  test "validate_pipeline takes parameters and refuses an undeclared read", ctx do
    {:ok, result} =
      run(
        :validate_pipeline,
        %{
          name: "p",
          host_pattern: "api.example.com",
          parameters: [%{"name" => "name"}],
          before: [read("nmae")],
          implementation: [@continue]
        },
        ctx
      )

    refute result.valid
    assert Enum.any?(result.errors, &(&1.node == "read-nmae"))
  end

  test "update_pipeline changes the parameters and returns the warnings", ctx do
    callee = greeting(ctx)

    {:ok, updated} =
      run(
        :update_pipeline,
        %{pipeline_id: callee.id, parameters: @parameters ++ [%{"name" => "extra"}]},
        ctx
      )

    assert length(updated.parameters) == 3
    assert Enum.any?(updated.warnings, &(&1 =~ "extra" and &1 =~ "no step reads"))
  end

  test "get_pipeline returns the parameters and what each caller passes", ctx do
    callee = greeting(ctx)

    {:ok, caller} =
      run(
        :create_pipeline,
        %{
          name: "example · hello",
          host_pattern: "api.example.com",
          before: [call(callee.id, ["name"])],
          implementation: [@continue]
        },
        ctx
      )

    {:ok, got} = run(:get_pipeline, %{pipeline_id: callee.id}, ctx)

    assert length(got.parameters) == 2

    assert [%{id: id, name: "example · hello", calls: [%{step_id: "greet", passes: ["name"]}]}] =
             got.callers

    assert id == caller.id
  end
end
