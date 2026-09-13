defmodule ReactiveProxy.Testing.EnvironmentDestroyCacheTest do
  @moduledoc """
  Deleting an environment cascades its variables away in the database but
  left the substitutor's cached copies, which kept resolving until another
  variable in the tenant changed.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Testing.{Environment, Variable, VariableSubstitutor}

  test "destroying an environment drops the tenant's cached variables" do
    tenant = ReactiveProxy.TestHelpers.create_tenant()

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

    :ok = Environment.destroy(env, tenant: tenant.id, authorize?: false)

    assert :ets.lookup(:variable_substitutor_cache, {tenant.id, env.id}) == []
    assert VariableSubstitutor.load_variables(tenant.id, env.id) == %{}
  end
end
