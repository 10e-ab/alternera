defmodule AlterneraProxy.Pipelines.AsyncSaveTest do
  @moduledoc """
  An Async step (`Constructs.Async`) on save: a node of its own type that
  names an existing pipeline and, when it names one, a proxy user granted
  to pipelines, or holds steps of its own. Once saved it counts as a
  call of the pipeline it starts (`Pipelines.Callers`), so that pipeline
  cannot be deleted under it, and an export names both.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Pipelines.Callers
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.Step
  alias AlterneraProxy.Pipelines.Validation

  @continue %{"id" => "next", "type" => "continue"}

  setup do
    tenant = create_tenant()
    callee = insert_pipeline(%{tenant_id: tenant.id, name: "audit", host_pattern: "audit.test"})
    %{tenant: tenant, callee: callee}
  end

  defp async(settings),
    do: %{"id" => "start-audit", "type" => "async", "settings" => settings}

  defp validate(tenant, step, section \\ :before) do
    Validation.validate(
      Map.merge(
        %{name: "caller", host_pattern: "api.example.com", implementation: [@continue]},
        %{section => [step]}
      ),
      tenant_id: tenant.id
    )
  end

  # An Async that holds its own steps.
  defp inline(steps, settings \\ %{"inputs" => [%{"name" => "order", "value" => "${path}"}]}),
    do: %{"id" => "start-audit", "type" => "async", "settings" => settings, "steps" => steps}

  defp ret(value, id \\ "ret"),
    do: %{"id" => id, "plugin" => "return", "settings" => %{"value" => value}}

  defp messages(result), do: Enum.map(result.errors, & &1.message)

  test "a step that names an existing pipeline saves, without a proxy user", ctx do
    result = validate(ctx.tenant, async(%{"pipeline_id" => to_string(ctx.callee.id)}))

    assert messages(result) == []
    assert [%{"type" => "async", "id" => "start-audit"}] = result.before
  end

  test "a named proxy user must be one pipelines may act as", ctx do
    granted = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true})
    ungranted = create_proxy_user(ctx.tenant)
    id = to_string(ctx.callee.id)

    assert messages(
             validate(ctx.tenant, async(%{"pipeline_id" => id, "proxy_user_id" => granted.id}))
           ) ==
             []

    assert [message] =
             messages(
               validate(
                 ctx.tenant,
                 async(%{"pipeline_id" => id, "proxy_user_id" => ungranted.id})
               )
             )

    assert message =~ "the proxy user #{ungranted.id} is not one of this tenant's active users"
  end

  test "an empty proxy user is none, not a user to check", ctx do
    id = to_string(ctx.callee.id)

    assert messages(validate(ctx.tenant, async(%{"pipeline_id" => id, "proxy_user_id" => ""}))) ==
             []
  end

  test "a pipeline that does not exist is refused", ctx do
    assert [message] =
             messages(validate(ctx.tenant, async(%{"pipeline_id" => Ecto.UUID.generate()})))

    assert message =~ "does not exist"
  end

  test "a step with neither a pipeline nor steps, or with both, is refused", ctx do
    assert [message] = messages(validate(ctx.tenant, async(%{})))
    assert message =~ "an async names the pipeline it starts (pipeline_id) or holds steps"

    both = inline([ret("x")], %{"pipeline_id" => to_string(ctx.callee.id)})
    assert [message] = messages(validate(ctx.tenant, both))
    assert message =~ "an async runs its own steps or a pipeline, not both"

    assert [message] = messages(validate(ctx.tenant, inline([])))
    assert message =~ "an async with its own steps needs at least one step"
  end

  describe "an Async that holds its own steps" do
    test "saves in any section, its steps reading its inputs", ctx do
      for section <- [:before, :after, :on_error] do
        result = validate(ctx.tenant, inline([ret("${input.order}")]), section)
        assert messages(result) == [], "in #{section}"
      end

      result = validate(ctx.tenant, inline([ret("${input.order}")]))
      assert [%{"type" => "async", "steps" => [%{"id" => "ret"}]}] = result.before
    end

    test "keeps its steps' ids unique with the pipeline's", ctx do
      step = inline([ret("x", "next")])
      assert Enum.any?(messages(validate(ctx.tenant, step)), &(&1 =~ "next"))
    end

    test "holds no pivot", ctx do
      assert [_ | _] =
               messages(validate(ctx.tenant, inline([%{"id" => "c", "type" => "continue"}])))
    end

    test "passes in only what its inputs pass", ctx do
      assert [message] = messages(validate(ctx.tenant, inline([ret("${input.other}")])))
      assert message =~ "reads input other, which Async start-audit does not pass"
      assert message =~ "add it to the async step's inputs"

      assert [message] = messages(validate(ctx.tenant, inline([ret("${input.item}")])))
      assert message =~ "reads input item"
    end

    test "reads no variable it does not write", ctx do
      set = %{
        "id" => "keep",
        "plugin" => "set",
        "settings" => %{
          "values" => [%{"to" => %{"in" => "vars", "name" => "seen"}, "value" => "1"}]
        }
      }

      outer = Map.put(inline([ret("${var.seen}")]), "id", "start-audit")

      result =
        Validation.validate(
          %{
            name: "caller",
            host_pattern: "api.example.com",
            before: [set, outer],
            implementation: [@continue]
          },
          tenant_id: ctx.tenant.id
        )

      assert [message] = messages(result)
      assert message =~ "reads variable seen, which no step inside Async start-audit writes"
      assert message =~ "pass it to the async step as an input"
    end

    test "calls no pipeline and is a call site of none", ctx do
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "caller",
        host_pattern: "api.example.com",
        before: [inline([ret("${input.order}")])],
        implementation: [@continue]
      })

      assert {:ok, []} = Callers.call_sites(ctx.callee)
    end

    test "is read from pipeline text with its configuration and steps" do
      text = """
      name: x
      before:
        - id: start-audit
          type: async
          configuration:
            inputs:
              - {name: order, value: "${path}"}
          steps:
            - id: ret
              plugin: return
              configuration: {value: "${input.order}"}
      """

      assert {:ok, fields} = PipelineText.parse(text)

      assert [
               %{
                 "type" => "async",
                 "settings" => %{"inputs" => [%{"name" => "order"}]},
                 "steps" => [%{"id" => "ret", "plugin" => "return"}]
               }
             ] = fields["before"]
    end
  end

  test "an Async step stored as a plugin is refused", ctx do
    step = %{
      "id" => "start-audit",
      "plugin" => "async",
      "settings" => %{"pipeline_id" => to_string(ctx.callee.id)}
    }

    assert Enum.any?(
             messages(validate(ctx.tenant, step)),
             &(&1 =~ ~s(write it as {"type": "async"))
           )
  end

  test "a saved step is a call of the pipeline it starts, and the export names both", ctx do
    user = create_proxy_user(ctx.tenant, %{pipelines_may_act_as: true, display_name: "auditor"})
    step = async(%{"pipeline_id" => to_string(ctx.callee.id), "proxy_user_id" => user.id})

    assert Node.pipeline_step?(step)

    caller =
      insert_pipeline(%{
        tenant_id: ctx.tenant.id,
        name: "caller",
        host_pattern: "api.example.com",
        before: [step],
        implementation: [@continue]
      })

    assert {:ok, [%{name: "caller", calls: [%{step_id: "start-audit", passes: []}]}]} =
             Callers.call_sites(ctx.callee)

    exported = Exporter.export_pipeline(caller)

    assert [%{"configuration" => %{"pipeline_name" => "audit", "proxy_user_name" => "auditor"}}] =
             exported["before"]
  end

  test "Step.normalize/1 keeps an editing draft's parked steps, as a For each's" do
    parked = [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}]

    assert {:ok, %{"parked_steps" => [%{"id" => "ret"}]}} =
             Step.normalize(Map.put(async(%{"pipeline_id" => "p"}), "parked_steps", parked))
  end
end
