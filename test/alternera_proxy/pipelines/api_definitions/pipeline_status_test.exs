defmodule AlterneraProxy.Pipelines.ApiDefinitions.PipelineStatusTest do
  @moduledoc """
  Where a pipeline stands against the tenant's API definitions
  (`ApiDefinitions.PipelineStatus`): the operations it answers with their
  drift, the ones it only wraps, whether it can be added, and no entry
  for a definition that does not cover it.
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions.PipelineStatus
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @host "shop.example.com"

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    {:ok, tenant: tenant, user: user}
  end

  defp pipeline!(ctx, name, conditions, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: conditions,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      tenant: ctx.tenant.id,
      actor: ctx.user
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp method(m), do: %{"type" => "method", "operator" => "equals", "value" => m}
  defp template(t), do: %{"type" => "path", "operator" => "template", "pattern" => t}

  defp definition!(ctx, name, paths, attrs \\ %{}) do
    {:ok, definition} =
      %{
        tenant_id: ctx.tenant.id,
        name: name,
        namespace: "shop",
        hosts: [@host],
        document: %{
          "openapi" => "3.1.0",
          "info" => %{"title" => name, "version" => "1"},
          "paths" => paths
        }
      }
      |> Map.merge(attrs)
      |> ApiDefinition.create(actor: ctx.user, tenant: ctx.tenant.id)

    definition
  end

  @get_order %{
    "get" => %{
      "operationId" => "Get order",
      "parameters" => [%{"name" => "id", "in" => "path", "required" => true}],
      "responses" => %{}
    }
  }

  test "an endpoint lists its operations with their drift; a wrapper the ones it wraps", ctx do
    wrapper =
      pipeline!(ctx, "Auth", [], %{
        priority: 10,
        implementation: [%{"id" => "continue", "type" => "continue"}]
      })

    endpoint = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])

    definition =
      definition!(ctx, "Shop", %{
        "/orders/{id}" => put_in(@get_order, ["get", "operationId"], "Other name")
      })

    assert [
             %{
               id: id,
               name: "Shop",
               state: :implements,
               operations: [%{key: "GET /orders/{id}", drift?: true, differing: 1}]
             }
           ] = PipelineStatus.of(endpoint, ctx.tenant.id, ctx.user)

    assert id == definition.id

    assert [%{state: :wraps, operations: [%{key: "GET /orders/{id}"}]}] =
             PipelineStatus.of(wrapper, ctx.tenant.id, ctx.user)
  end

  test "a pipeline no operation reaches is addable or says why not", ctx do
    definition!(ctx, "Shop", %{})
    addable = pipeline!(ctx, "Get order", [method("GET"), template("/orders/{id}")])
    no_method = pipeline!(ctx, "Lines", [template("/lines")])

    assert [%{name: "Shop", state: :addable, operations: []}] =
             PipelineStatus.of(addable, ctx.tenant.id, ctx.user)

    assert [%{state: {:skip, reason}}] = PipelineStatus.of(no_method, ctx.tenant.id, ctx.user)
    assert is_binary(reason)
  end

  test "a definition elsewhere is no entry", ctx do
    definition!(ctx, "Elsewhere", %{}, %{hosts: ["other.example.com"]})
    definition!(ctx, "Other version", %{}, %{base_path: "/v2", namespace: "shop-v2"})
    pipeline = pipeline!(ctx, "Get order", [method("GET"), template("/v1/orders/{id}")])

    assert PipelineStatus.of(pipeline, ctx.tenant.id, ctx.user) == []
  end
end
