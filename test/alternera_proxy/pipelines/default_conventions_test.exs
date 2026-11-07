defmodule AlterneraProxy.Pipelines.DefaultConventionsTest do
  @moduledoc """
  A new tenant starts with `Conventions.default_rules/0`: a new pipeline
  saved through the MCP tools comes with its tests.
  """
  # async: false — turns on the global app-env key `:seed_default_conventions`,
  # which the test environment leaves off for its fixture tenants.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Convention
  alias AlterneraProxy.TestHelpers

  setup do
    previous = Application.get_env(:alternera_proxy, :seed_default_conventions)
    Application.put_env(:alternera_proxy, :seed_default_conventions, true)
    on_exit(fn -> Application.put_env(:alternera_proxy, :seed_default_conventions, previous) end)
  end

  test "a new tenant refuses a new pipeline saved over MCP without its tests" do
    tenant = TestHelpers.create_tenant()

    assert [rule] = Convention.list_conventions!(tenant: tenant.id, authorize?: false)
    assert rule.applies_to == :pipeline_needs_test
    assert rule.severity == :refuse
    assert rule.enabled

    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    result =
      PipelinesTools
      |> Ash.ActionInput.for_action(
        :save_pipeline_text,
        %{
          text: """
          name: orders
          host_pattern: api.shop.example
          implementation:
            - id: upstream
              plugin: upstream
          """
        },
        actor: actor,
        tenant: tenant.id
      )
      |> Ash.run_action()

    assert {:error, error} = result
    assert Exception.message(error) =~ "Nothing was saved: A new pipeline is saved with the tests"
  end
end
