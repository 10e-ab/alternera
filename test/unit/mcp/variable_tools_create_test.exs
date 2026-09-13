defmodule ReactiveProxy.Mcp.VariableToolsCreateTest do
  @moduledoc """
  The MCP `create_variable` tool documented `is_global` as defaulting to true
  while the attribute defaulted to false, so a call with only a key and a
  value was refused for its missing environment. The default now follows
  whether an environment was given.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.AdminTools
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxy.Testing.Environment

  defp actor, do: %{__metadata__: %{api_key: %{role: :tenant_admin}}}

  defp run(args, tenant) do
    AdminTools
    |> Ash.ActionInput.for_action(:create_variable, args, actor: actor(), tenant: tenant.id)
    |> Ash.run_action()
  end

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  test "key and value alone create a global variable", %{tenant: tenant} do
    assert {:ok, %{is_global: true, environment_id: nil, key: "ONLY_KEY"}} =
             run(%{key: "ONLY_KEY", value: "v"}, tenant)
  end

  test "an environment_id alone creates an environment variable", %{tenant: tenant} do
    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Dev"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    assert {:ok, %{is_global: false, environment_id: env_id}} =
             run(%{key: "IN_ENV", value: "v", environment_id: env.id}, tenant)

    assert env_id == env.id
  end

  test "an explicit is_global: false without an environment is still refused", %{tenant: tenant} do
    assert {:error, _} = run(%{key: "NOWHERE", value: "v", is_global: false}, tenant)
  end
end
