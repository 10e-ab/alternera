defmodule AlterneraProxy.Integration.ProbeVariableSubstitutionTest do
  @moduledoc """
  Integration tests for probe execution with variable substitution.

  These tests verify the complete flow from variable storage to probe execution
  with substituted values and secret masking.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Testing.Environment
  alias AlterneraProxy.Testing.ProbeExecutor
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestExecution
  alias AlterneraProxy.Testing.Variable
  alias AlterneraProxy.Testing.VariableSubstitutor
  alias AlterneraProxy.VariablePlaceholders

  describe "probe execution with variable substitution" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      # First environment created is automatically set as active
      {:ok, env} =
        Environment
        |> Ash.Changeset.for_create(
          :create,
          %{name: "Production"},
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      {:ok, tenant_id: tenant.id, environment_id: env.id}
    end

    test "substitutes variables in target_url", %{tenant_id: tenant_id, environment_id: env_id} do
      {:ok, _var} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://api.example.com", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      # Test the substitution logic with a sample probe URL
      probe_url = "{{BASE_URL}}/health"

      variables = VariableSubstitutor.load_variables(tenant_id, env_id)
      substituted_url = VariablePlaceholders.substitute(probe_url, variables)

      assert substituted_url == "https://api.example.com/health"
    end

    test "substitutes variables in headers", %{tenant_id: tenant_id, environment_id: env_id} do
      {:ok, _var} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_KEY", value: "secret-token-123", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      headers = %{
        "Authorization" => "Bearer {{API_KEY}}",
        "Content-Type" => "application/json"
      }

      variables = VariableSubstitutor.load_variables(tenant_id, env_id)
      substituted_headers = VariablePlaceholders.substitute_map(headers, variables)

      assert substituted_headers["Authorization"] == "Bearer secret-token-123"
      assert substituted_headers["Content-Type"] == "application/json"
    end

    test "substitutes variables in request body", %{tenant_id: tenant_id, environment_id: env_id} do
      {:ok, _var} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "CLIENT_ID", value: "my-client-123", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      body = ~s({"client_id": "{{CLIENT_ID}}", "action": "test"})

      variables = VariableSubstitutor.load_variables(tenant_id, env_id)
      substituted_body = VariablePlaceholders.substitute(body, variables)

      assert substituted_body == ~s({"client_id": "my-client-123", "action": "test"})
    end
  end

  describe "variables_used on a probe execution" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      for {key, value, secret?} <- [
            {"PROBE_HOST", "127.0.0.1:9", false},
            {"PROBE_TOKEN", "super-secret-key-abc123", true}
          ] do
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: key, value: value, is_secret: secret?, is_global: true},
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id, authorize?: false)
      end

      probe =
        Test
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Variables probe #{System.unique_integer([:positive])}",
            type: :probe,
            enabled: true,
            status_code: 200,
            target_url: "http://{{PROBE_HOST}}/health",
            request_headers: %{"authorization" => "Bearer {{PROBE_TOKEN}}"},
            timeout_ms: 1_000,
            conditions: %{}
          },
          authorize?: false
        )
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, tenant_id: tenant.id, probe: probe}
    end

    test "records a plain variable's value and a secret's mask", %{
      tenant_id: tenant_id,
      probe: probe
    } do
      expected = %{"PROBE_HOST" => "127.0.0.1:9", "PROBE_TOKEN" => Variable.masked_value()}

      assert {:ok, execution} = ProbeExecutor.execute(probe, tenant_id, environment_id: nil)
      assert execution.variables_used == expected

      # And as read back from the jsonb column. Executions live in a partitioned
      # table that refuses an unbounded read.
      since = DateTime.add(DateTime.utc_now(), -60, :second)

      assert [%{variables_used: ^expected}] =
               TestExecution
               |> Ash.Query.filter(id == ^execution.id and inserted_at >= ^since)
               |> Ash.read!(authorize?: false, tenant: tenant_id)
    end
  end

  describe "environment variable overrides global variable" do
    setup do
      tenant = AlterneraProxy.TestHelpers.create_tenant()

      # First environment is automatically active
      {:ok, dev_env} =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Development"}, tenant: tenant.id)
        |> Ash.create(tenant: tenant.id, authorize?: false)

      # Second environment is created inactive
      {:ok, prod_env} =
        Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant.id)
        |> Ash.create(tenant: tenant.id, authorize?: false)

      # Activate the Production environment
      {:ok, _prod_env} =
        Environment
        |> Ash.ActionInput.for_action(:set_active, %{id: prod_env.id},
          tenant: tenant.id,
          authorize?: false
        )
        |> Ash.run_action()

      # Global variable
      {:ok, _global} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://global.example.com", is_global: true},
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      # Dev environment override
      {:ok, _dev_var} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://dev.example.com", environment_id: dev_env.id},
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      # Prod environment override
      {:ok, _prod_var} =
        Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://prod.example.com", environment_id: prod_env.id},
          tenant: tenant.id
        )
        |> Ash.create(tenant: tenant.id, authorize?: false)

      {:ok, tenant_id: tenant.id, dev_env_id: dev_env.id, prod_env_id: prod_env.id}
    end

    test "uses global value when no environment specified", %{tenant_id: tenant_id} do
      variables = VariableSubstitutor.load_variables(tenant_id, nil)

      assert variables["BASE_URL"] == "https://global.example.com"
    end

    test "uses dev environment value when dev environment active", %{
      tenant_id: tenant_id,
      dev_env_id: dev_env_id
    } do
      variables = VariableSubstitutor.load_variables(tenant_id, dev_env_id)

      assert variables["BASE_URL"] == "https://dev.example.com"
    end

    test "uses prod environment value when prod environment active", %{
      tenant_id: tenant_id,
      prod_env_id: prod_env_id
    } do
      variables = VariableSubstitutor.load_variables(tenant_id, prod_env_id)

      assert variables["BASE_URL"] == "https://prod.example.com"
    end

    test "probe uses correct environment values for substitution", %{
      tenant_id: tenant_id,
      prod_env_id: prod_env_id
    } do
      url_template = "{{BASE_URL}}/api/v1/users"

      variables = VariableSubstitutor.load_variables(tenant_id, prod_env_id)
      substituted = VariablePlaceholders.substitute(url_template, variables)

      assert substituted == "https://prod.example.com/api/v1/users"
    end
  end
end
