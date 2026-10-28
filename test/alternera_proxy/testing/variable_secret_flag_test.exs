defmodule AlterneraProxy.Testing.VariableSecretFlagTest do
  @moduledoc """
  Clearing `is_secret` never reveals the stored value, for any role: the
  update must carry a fresh value, and the ciphertext is never decrypted by
  the action.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.Variable

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    var =
      Variable
      |> Ash.Changeset.for_create(
        :create,
        %{key: "FLAG_SECRET", value: "hunter2", is_secret: true, is_global: true},
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    %{tenant: tenant, var: var}
  end

  defp actor_with_role(tenant, role) do
    user = AlterneraProxy.TestHelpers.create_user()
    AlterneraProxy.TestHelpers.create_membership(user, tenant, role)
    user
  end

  defp clear_flag(var, tenant, actor, extra) do
    var
    |> Ash.Changeset.for_update(:update, Map.merge(%{is_secret: false}, extra),
      tenant: tenant.id,
      actor: actor
    )
    |> Ash.update()
  end

  defp assert_refused_and_untouched(result, var, tenant) do
    assert {:error, error} = result
    assert Exception.message(error) =~ "stored secret is not revealed"

    stored = Ash.get!(Variable, var.id, tenant: tenant.id, authorize?: false)
    assert stored.is_secret == true
    assert stored.value == nil
    assert stored.encrypted_value == var.encrypted_value
  end

  for role <- ["test_admin", "tenant_admin"] do
    test "a #{role} clearing is_secret with no value is refused", %{tenant: tenant, var: var} do
      actor = actor_with_role(tenant, unquote(role))
      assert_refused_and_untouched(clear_flag(var, tenant, actor, %{}), var, tenant)
    end
  end

  test "clearing is_secret with a new value stores it and drops the ciphertext", %{
    tenant: tenant,
    var: var
  } do
    actor = actor_with_role(tenant, "tenant_admin")

    assert {:ok, updated} = clear_flag(var, tenant, actor, %{value: "fresh"})
    assert updated.is_secret == false
    assert updated.value == "fresh"
    assert updated.encrypted_value == nil
  end

  test "the masked placeholder does not count as a new value", %{tenant: tenant, var: var} do
    actor = actor_with_role(tenant, "tenant_admin")

    assert_refused_and_untouched(
      clear_flag(var, tenant, actor, %{value: Variable.masked_value()}),
      var,
      tenant
    )
  end

  test "an empty string does not count as a new value", %{tenant: tenant, var: var} do
    actor = actor_with_role(tenant, "test_admin")
    assert_refused_and_untouched(clear_flag(var, tenant, actor, %{value: ""}), var, tenant)
  end
end
