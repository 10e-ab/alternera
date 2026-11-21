defmodule AlterneraProxy.Pipelines.SaveChecksTenantTest do
  @moduledoc """
  The save checks that place steps in their phases (`FlowCheck`'s phase
  errors, `Changes.ValidateDeclarations`' body steps) prepare the steps for
  the pipeline's tenant: a step that names an API definition has no phases
  until its definition is read, so without the tenant a Validate API step
  that works on the body looked like a head step and these checks missed it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Validation

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    user =
      AlterneraProxy.TestHelpers.create_user(%{
        email: "save-checks-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["shop.example.com"],
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: user,
        tenant: tenant.id
      )

    {:ok, tenant_id: tenant.id}
  end

  # In After it checks the response against Shop, body included: a
  # response-body step.
  defp check_response,
    do: %{
      "id" => "check",
      "plugin" => "validate_api",
      "settings" => %{"api_definition" => "Shop"}
    }

  defp attrs(extra) do
    Map.merge(
      %{
        name: "shop",
        host_pattern: "shop.example.com",
        priority: 100,
        conditions: [],
        before: [],
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: []
      },
      extra
    )
  end

  defp messages(result), do: Enum.map(result.errors, & &1.message)

  test "a Validate API step above a response cache's Close is refused", %{tenant_id: t} do
    result =
      attrs(%{
        before: [%{"id" => "rc", "plugin" => "response_cache", "settings" => %{}}],
        after: [
          check_response(),
          %{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}
        ]
      })
      |> Validation.validate(tenant_id: t)

    refute result.valid

    assert Enum.any?(
             messages(result),
             &(&1 =~ "works on the response body above the Close of the response cache rc")
           ),
           inspect(result.errors)
  end

  test "an inner parameter written after a Validate API body step is refused", %{tenant_id: t} do
    AlterneraProxy.PipelineFactory.insert_pipeline(%{
      tenant_id: t,
      name: "platform",
      host_pattern: "shop.example.com",
      priority: 50,
      conditions: [],
      parameters: [
        %{"name" => "health", "required" => false, "type" => "json", "kind" => "inner"}
      ],
      before: [],
      implementation: [%{"id" => "next", "type" => "continue"}],
      after: []
    })

    fill = %{
      "id" => "fill",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "outer", "name" => "health"}}]
      }
    }

    result =
      attrs(%{
        implementation: [
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ],
        after: [check_response(), fill]
      })
      |> Validation.validate(tenant_id: t)

    refute result.valid

    assert Enum.any?(
             messages(result),
             &(&1 =~ "writes inner parameter health after the response head")
           ),
           inspect(result.errors)
  end

  test "a partial write is checked against the stored Before's response cache", %{tenant_id: t} do
    close = %{"id" => "rc-close", "plugin" => "close", "settings" => %{"of" => "rc"}}

    stored =
      AlterneraProxy.PipelineFactory.insert_pipeline(
        attrs(%{
          tenant_id: t,
          before: [%{"id" => "rc", "plugin" => "response_cache", "settings" => %{}}],
          after: [close]
        })
      )

    # Only After is written; the cache it closes is in the stored Before.
    result =
      Validation.validate(%{after: [check_response(), close]}, tenant_id: t, pipeline: stored)

    refute result.valid

    assert Enum.any?(
             messages(result),
             &(&1 =~ "works on the response body above the Close of the response cache rc")
           ),
           inspect(result.errors)
  end

  test "a context written by a Validate API body step is refused", %{tenant_id: t} do
    check_request = %{
      "id" => "check",
      "plugin" => "validate_api",
      "settings" => %{
        "api_definition" => "Shop",
        "on_invalid" => "continue",
        "targets" => [%{"output" => "valid", "to" => %{"in" => "context", "name" => "valid"}}]
      }
    }

    result =
      attrs(%{
        context: [%{"name" => "valid", "type" => "json"}],
        before: [check_request],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })
      |> Validation.validate(tenant_id: t)

    refute result.valid

    assert Enum.any?(
             messages(result),
             &(&1 =~ "writes context valid but reads the request body")
           ),
           inspect(result.errors)
  end
end
