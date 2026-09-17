defmodule ReactiveProxy.Testing.EnvironmentPolicyTest do
  @moduledoc """
  `Environment`'s create policy was `authorize_if always()` with no licence
  gate, so any authenticated user could create environments in any tenant over
  the API. Writes now follow the same rules as `Variable`.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Testing.Environment

  setup do
    %{tenant: ReactiveProxy.TestHelpers.create_tenant()}
  end

  defp create(tenant, user, name) do
    Environment
    |> Ash.Changeset.for_create(:create, %{name: name}, tenant: tenant.id, actor: user)
    |> Ash.create(tenant: tenant.id, actor: user)
  end

  test "a test_admin member can create", %{tenant: tenant} do
    user = ReactiveProxy.TestHelpers.create_user()
    ReactiveProxy.TestHelpers.create_membership(user, tenant, "test_admin")

    assert {:ok, _} = create(tenant, user, "Allowed")
  end

  test "a non-member is refused", %{tenant: tenant} do
    user = ReactiveProxy.TestHelpers.create_user()

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Outsider")
  end

  test "a log_viewer member is refused", %{tenant: tenant} do
    user = ReactiveProxy.TestHelpers.create_user()
    ReactiveProxy.TestHelpers.create_membership(user, tenant, "log_viewer")

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Viewer")
  end

  test "without the variables feature even a tenant admin is refused", %{tenant: tenant} do
    user = ReactiveProxy.TestHelpers.create_user()
    ReactiveProxy.TestHelpers.create_membership(user, tenant, "tenant_admin")
    ReactiveProxy.Licensing.put_test_override(:features, %{variables: false})

    assert {:error, %Ash.Error.Forbidden{}} = create(tenant, user, "Unlicensed")
  end
end
