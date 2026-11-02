defmodule AlterneraProxy.Testing.VariableSubstitutorTest do
  @moduledoc """
  Unit tests for the VariableSubstitutor module.

  Tests variable extraction, substitution, and masking functionality.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.VariableSubstitutor

  describe "load_variables/2" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()
      {:ok, tenant_id: tenant.id}
    end

    test "returns empty map when no variables exist", %{tenant_id: tenant_id} do
      result = VariableSubstitutor.load_variables(tenant_id, nil)
      assert result == %{}
    end

    test "loads global variables", %{tenant_id: tenant_id} do
      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "GLOBAL_URL", value: "https://global.com", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      result = VariableSubstitutor.load_variables(tenant_id, nil)

      assert result["GLOBAL_URL"] == "https://global.com"
    end

    test "loads environment variables when environment_id provided", %{tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "ENV_URL", value: "https://prod.com", environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      result = VariableSubstitutor.load_variables(tenant_id, env.id)

      assert result["ENV_URL"] == "https://prod.com"
    end

    test "environment variables override global variables", %{tenant_id: tenant_id} do
      {:ok, env} =
        AlterneraProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _global_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://global.com", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _env_var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://prod.com", environment_id: env.id},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      result = VariableSubstitutor.load_variables(tenant_id, env.id)

      assert result["BASE_URL"] == "https://prod.com"
    end

    test "decrypts secret values", %{tenant_id: tenant_id} do
      {:ok, _var} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_SECRET", value: "super-secret-value", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      result = VariableSubstitutor.load_variables(tenant_id, nil)

      assert result["API_SECRET"] == "super-secret-value"
    end

    test "returns secret keys list", %{tenant_id: tenant_id} do
      {:ok, _var1} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_KEY", value: "secret", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var2} =
        AlterneraProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://example.com", is_secret: false, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {_variables, secret_keys} = VariableSubstitutor.load_variables_with_secrets(tenant_id, nil)

      assert "API_KEY" in secret_keys
      refute "BASE_URL" in secret_keys
    end
  end
end

defmodule AlterneraProxy.Testing.VariableSubstitutorFailedReadTest do
  @moduledoc """
  A read of the variables that fails is not cached: the caller runs once
  without variables and the next one asks again. Until 2026-11-02 the
  empty map was cached and stood until the tenant's next variable write.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.VariableSubstitutor

  # An id the query rejects: the read fails rather than returning no rows,
  # which is what a database error looks like from here.
  @unreadable_tenant "not-a-uuid"

  test "a failed read answers no variables and caches nothing" do
    VariableSubstitutor.init_cache()

    assert {%{}, []} = VariableSubstitutor.load_variables_with_secrets(@unreadable_tenant, nil)
    assert :ets.lookup(:variable_substitutor_cache, {@unreadable_tenant, nil}) == []
  end
end
