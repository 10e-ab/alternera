defmodule AlterneraProxy.Pipelines.ValidateTenantVarsTest do
  @moduledoc """
  `Pipelines.Changes.ValidateTenantVars`: a pipeline write is refused for a
  secret reference where only plain ones are allowed, for a reference
  whose kind disagrees with its variable, and for a new reference when
  licensing does not cover variables; a name the tenant does not define is
  accepted (the step fails until it is), and what the stored pipeline
  already held is not checked again.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TenantVarFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    create_variable(tenant.id, "TOKEN", "s3cr3t-value", secret: true)
    create_variable(tenant.id, "ENV", "staging")
    %{tenant: tenant}
  end

  defp header(value),
    do: %{
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"X-A" => value}}]}
    }

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "p#{System.unique_integer([:positive])}",
          host_pattern: "a.test"
        },
        attrs
      )
      |> PipelineFactory.to_flow()
    )
    |> Ash.create(authorize?: false, tenant: tenant.id)
  end

  defp messages({:error, %{errors: errors}}), do: Enum.map(errors, & &1.message)

  test "both kinds where they belong are accepted", %{tenant: tenant} do
    assert {:ok, _} =
             create_pipeline(tenant, %{on_receive: [header("Bearer {{secret.TOKEN}} {{ENV}}")]})
  end

  test "a name the tenant does not define is accepted", %{tenant: tenant} do
    assert {:ok, _} = create_pipeline(tenant, %{on_receive: [header("{{NOT_YET}}")]})
  end

  test "a secret reference where only plain ones go is refused", %{tenant: tenant} do
    result =
      create_pipeline(tenant, %{
        on_receive: [%{"plugin" => "fail", "settings" => %{"message" => "{{secret.TOKEN}}"}}]
      })

    assert [message] = messages(result)
    assert message =~ "cannot be used in this setting"

    result =
      create_pipeline(tenant, %{
        conditions: [
          %{
            "type" => "header",
            "name" => "x",
            "operator" => "equals",
            "value" => "{{secret.TOKEN}}"
          }
        ]
      })

    assert [message] = messages(result)
    assert message =~ "cannot be used in this setting"
  end

  # A Call runs its callee in this exchange, so a secret input stays a
  # reference only its upstream write fills; an Async run has a request of
  # its own, which could not fill one stamped here.
  test "a secret goes into a Call's input, not an Async's", %{tenant: tenant} do
    inputs = [%{"name" => "key", "value" => "{{secret.TOKEN}}"}]
    {:ok, callee} = create_pipeline(tenant, %{private: true})

    call = %{
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee.id, "inputs" => inputs}
    }

    assert {:ok, _} = create_pipeline(tenant, %{on_receive: [call]})

    async = %{
      "type" => "async",
      "settings" => %{"pipeline_id" => callee.id, "inputs" => inputs}
    }

    assert [message] = messages(create_pipeline(tenant, %{on_receive: [async]}))
    assert message =~ "cannot be used in this setting"
  end

  test "a reference whose kind disagrees with its variable is refused", %{tenant: tenant} do
    assert [message] = messages(create_pipeline(tenant, %{on_receive: [header("{{TOKEN}}")]}))
    assert message =~ "reference it as {{secret.TOKEN}}"

    assert [message] =
             messages(create_pipeline(tenant, %{on_receive: [header("{{secret.ENV}}")]}))

    assert message =~ "reference it as {{ENV}}"
  end

  test "a branch condition's plain reference is accepted, a secret one refused", %{tenant: tenant} do
    choice = fn value ->
      %{
        "type" => "choice",
        "branches" => [
          %{
            "when" => [
              %{"type" => "header", "name" => "x", "operator" => "equals", "value" => value}
            ],
            "steps" => []
          }
        ]
      }
    end

    assert {:ok, _} = create_pipeline(tenant, %{on_receive: [choice.("{{ENV}}")]})
    assert [_] = messages(create_pipeline(tenant, %{on_receive: [choice.("{{secret.TOKEN}}")]}))
  end

  test "without the licence a new reference is refused, a stored one kept", %{tenant: tenant} do
    {:ok, pipeline} = create_pipeline(tenant, %{on_receive: [header("{{ENV}}")]})

    Licensing.put_test_override(:features, %{variables: false})

    assert [message] = messages(create_pipeline(tenant, %{on_receive: [header("{{ENV}}")]}))
    assert message =~ "variables licence feature"

    # The stored reference stays, and the rest of the pipeline can change.
    assert {:ok, _} =
             pipeline
             |> Ash.Changeset.for_update(
               :update,
               PipelineFactory.to_flow(%{on_receive: [header("{{ENV}}"), header("plain")]})
             )
             |> Ash.update(authorize?: false, tenant: tenant.id)

    assert {:ok, _} =
             pipeline
             |> Ash.Changeset.for_update(:update, %{name: "renamed"})
             |> Ash.update(authorize?: false, tenant: tenant.id)
  end
end
