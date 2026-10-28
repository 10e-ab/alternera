defmodule AlterneraProxy.Testing.EnvironmentDestroyCacheTest do
  @moduledoc """
  Deleting an environment cascades its variables away in the database but
  left the substitutor's cached copies, which kept resolving until another
  variable in the tenant changed.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.{Environment, Variable, VariableSubstitutor}

  test "destroying an environment drops the tenant's cached variables" do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Ephemeral"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: "ONLY_HERE", value: "v", is_global: false, environment_id: env.id},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    assert %{"ONLY_HERE" => "v"} = VariableSubstitutor.load_variables(tenant.id, env.id)
    assert [_] = :ets.lookup(:variable_substitutor_cache, {tenant.id, env.id})

    :ok = Ash.destroy(env, action: :destroy, tenant: tenant.id, authorize?: false)

    assert :ets.lookup(:variable_substitutor_cache, {tenant.id, env.id}) == []
    assert VariableSubstitutor.load_variables(tenant.id, env.id) == %{}
  end

  test "a copy cached again before the delete commits is dropped as well" do
    tenant = AlterneraProxy.TestHelpers.create_tenant()

    env =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "Racy"}, tenant: tenant.id)
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: "STILL_HERE", value: "v", is_global: false, environment_id: env.id},
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id, authorize?: false)

    cached = VariableSubstitutor.load_variables_with_secrets(tenant.id, env.id)

    # A request resolving {{VAR}} on another connection still sees the rows
    # until the transaction commits, and caches them. Stand in for it with a
    # hook that runs inside the transaction, after the action's own hooks:
    # the invalidation used to run in there too, before this re-cache.
    env
    |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, authorize?: false)
    |> Ash.Changeset.after_action(fn _changeset, record ->
      :ets.insert(:variable_substitutor_cache, {{tenant.id, env.id}, cached})
      {:ok, record}
    end)
    |> Ash.destroy!(tenant: tenant.id, authorize?: false)

    assert :ets.lookup(:variable_substitutor_cache, {tenant.id, env.id}) == []
  end
end
