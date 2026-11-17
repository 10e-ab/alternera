defmodule AlterneraProxy.Mcp.DriftFixesTest do
  @moduledoc """
  Drift fixes checked and saved (`Mcp.DriftFixes`): the definition's text
  and the pipelines in one transaction, and a refused definition taking
  the pipelines back with it.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.DriftFixes
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Read order",
          host_pattern: @host,
          priority: 100,
          conditions: [
            %{"type" => "method", "operator" => "equals", "value" => "GET"},
            %{"type" => "path", "operator" => "template", "pattern" => "/orders/{id}"}
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        tenant: tenant.id,
        actor: user
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [@host],
          source: """
          openapi: 3.1.0
          info: {title: Shop, version: "1"}
          paths:
            /orders/{id}:
              get:
                operationId: getOrder
                summary: Reads one order
                parameters:
                  - {name: id, in: path, required: true}
                responses:
                  "200": {description: ok}
          """
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok,
     context: %{tenant: tenant.id, actor: user},
     pipeline: pipeline,
     definition: definition,
     user: user}
  end

  defp ids(ctx) do
    {:ok, _report, items} = DriftFixes.suggest(ctx.definition)
    name = Enum.find(items, &(&1.fact == :name))
    summary = Enum.find(items, &(&1.fact == :summary))

    # The name to the definition, the summary to the pipeline.
    [
      Enum.find(name.options, &(&1.side == :definition)).id,
      Enum.find(summary.options, &(&1.side == :pipeline)).id
    ]
  end

  test "check shows both sides' changes and saves nothing", ctx do
    assert {:ok, %{definition: definition, pipelines: pipelines}} =
             DriftFixes.check(ctx.definition, ids(ctx), ctx.context)

    assert Enum.any?(definition.diff, &(&1 =~ "operationId: Read order"))
    assert [%{diff: lines}] = pipelines.pipelines
    assert Enum.any?(lines, &(&1 =~ "Reads one order"))

    assert Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.context.tenant, actor: ctx.user).description ==
             nil
  end

  test "save writes the definition and the pipeline together", ctx do
    assert {:ok, %{applied: applied, skipped: []}} =
             DriftFixes.save(ctx.definition, ids(ctx), ctx.context)

    assert length(applied) == 2

    definition =
      Ash.get!(ApiDefinition, ctx.definition.id, tenant: ctx.context.tenant, actor: ctx.user)

    assert definition.document["paths"]["/orders/{id}"]["get"]["operationId"] == "Read order"

    pipeline = Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.context.tenant, actor: ctx.user)
    assert pipeline.description == "Reads one order"

    {:ok, report, items} = DriftFixes.suggest(definition)
    assert items == []
    refute Enum.any?(report.operations, & &1.drift?)
  end

  test "a definition saved since refuses the save, and the pipeline stays as it was", ctx do
    stale = DateTime.add(ctx.definition.updated_at, -60, :second)

    assert {:error, message} =
             DriftFixes.save(ctx.definition, ids(ctx), ctx.context, expected_updated_at: stale)

    assert message =~ "Nothing was saved"
    assert message =~ "saved elsewhere"

    pipeline = Ash.get!(Pipeline, ctx.pipeline.id, tenant: ctx.context.tenant, actor: ctx.user)
    assert pipeline.description == nil
  end
end
