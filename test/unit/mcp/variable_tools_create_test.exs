defmodule AlterneraProxy.Mcp.VariableToolsCreateTest do
  @moduledoc """
  The MCP `create_variable` tool documented `is_global` as defaulting to true
  while the attribute defaulted to false, so a call with only a key and a
  value was refused for its missing environment. The default now follows
  whether an environment was given.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.Variable

  defp run(args, tenant), do: run(:create_variable, args, tenant)

  defp run(action, args, tenant) do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    AdminTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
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

  # 046 FR-020: a secret's value never comes back through MCP, only the mask.
  test "a secret variable comes back masked, a plain one as it is", %{tenant: tenant} do
    assert {:ok, %{value: masked, is_secret: true}} =
             run(%{key: "API_TOKEN", value: "s3cr3t-value", is_secret: true}, tenant)

    assert masked == Variable.masked_value()
    refute masked =~ "s3cr3t"

    assert {:ok, %{value: "plain-value", is_secret: false}} =
             run(%{key: "API_ENV", value: "plain-value"}, tenant)
  end

  # 047 FR-054: list_variables and get_variable return the same fixed mask,
  # eight bullets, whatever the value's length.
  test "list_variables and get_variable mask a secret as eight bullets", %{tenant: tenant} do
    assert {:ok, %{id: id}} =
             run(%{key: "LIST_TOKEN", value: "a-much-longer-s3cr3t", is_secret: true}, tenant)

    assert {:ok, %{variables: [listed]}} = run(:list_variables, %{}, tenant)
    assert %{key: "LIST_TOKEN", value: "••••••••", is_secret: true} = listed

    assert {:ok, %{value: "••••••••", is_secret: true}} =
             run(:get_variable, %{variable_id: id}, tenant)
  end
end
