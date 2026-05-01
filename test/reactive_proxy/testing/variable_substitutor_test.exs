defmodule ReactiveProxy.Testing.VariableSubstitutorTest do
  @moduledoc """
  Unit tests for the VariableSubstitutor module.

  Tests variable extraction, substitution, and masking functionality.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Testing.VariableSubstitutor

  describe "extract_variables/1" do
    test "extracts single variable from string" do
      assert ["API_KEY"] = VariableSubstitutor.extract_variables("Bearer {{API_KEY}}")
    end

    test "extracts multiple variables from string" do
      string = "{{BASE_URL}}/{{VERSION}}/users/{{USER_ID}}"
      result = VariableSubstitutor.extract_variables(string)

      assert "BASE_URL" in result
      assert "VERSION" in result
      assert "USER_ID" in result
      assert length(result) == 3
    end

    test "returns empty list for string without variables" do
      assert [] = VariableSubstitutor.extract_variables("no variables here")
    end

    test "handles empty string" do
      assert [] = VariableSubstitutor.extract_variables("")
    end

    test "handles variable with underscores and numbers" do
      assert ["MY_VAR_123"] = VariableSubstitutor.extract_variables("{{MY_VAR_123}}")
    end

    test "extracts duplicates only once" do
      string = "{{API_KEY}} and {{API_KEY}}"
      result = VariableSubstitutor.extract_variables(string)

      assert result == ["API_KEY"]
    end

    test "handles variable patterns with valid characters" do
      assert ["ABC_DEF_123"] = VariableSubstitutor.extract_variables("{{ABC_DEF_123}}")
    end

    test "ignores invalid variable patterns" do
      # lowercase not allowed per contract
      assert [] = VariableSubstitutor.extract_variables("{{invalid}}")
      # spaces not allowed
      assert [] = VariableSubstitutor.extract_variables("{{INVALID KEY}}")
      # dashes not allowed
      assert [] = VariableSubstitutor.extract_variables("{{INVALID-KEY}}")
    end
  end

  describe "substitute/2" do
    test "replaces single variable with value" do
      variables = %{"API_KEY" => "secret-123"}

      result = VariableSubstitutor.substitute("Bearer {{API_KEY}}", variables)

      assert result == "Bearer secret-123"
    end

    test "replaces multiple variables" do
      variables = %{
        "BASE_URL" => "https://api.example.com",
        "VERSION" => "v2"
      }

      result = VariableSubstitutor.substitute("{{BASE_URL}}/{{VERSION}}/users", variables)

      assert result == "https://api.example.com/v2/users"
    end

    test "leaves unmatched variables unchanged" do
      variables = %{"API_KEY" => "secret"}

      result = VariableSubstitutor.substitute("{{API_KEY}} and {{MISSING}}", variables)

      assert result == "secret and {{MISSING}}"
    end

    test "handles string without variables" do
      variables = %{"API_KEY" => "secret"}

      result = VariableSubstitutor.substitute("no variables", variables)

      assert result == "no variables"
    end

    test "handles empty string" do
      variables = %{"API_KEY" => "secret"}

      result = VariableSubstitutor.substitute("", variables)

      assert result == ""
    end

    test "handles empty variables map" do
      result = VariableSubstitutor.substitute("{{API_KEY}}", %{})

      assert result == "{{API_KEY}}"
    end

    test "handles multiple occurrences of same variable" do
      variables = %{"TOKEN" => "abc123"}

      result = VariableSubstitutor.substitute("{{TOKEN}}-{{TOKEN}}", variables)

      assert result == "abc123-abc123"
    end
  end

  describe "substitute_map/2" do
    test "substitutes variables in simple map values" do
      map = %{
        "url" => "{{BASE_URL}}/api",
        "auth" => "Bearer {{API_KEY}}"
      }

      variables = %{
        "BASE_URL" => "https://example.com",
        "API_KEY" => "secret"
      }

      result = VariableSubstitutor.substitute_map(map, variables)

      assert result["url"] == "https://example.com/api"
      assert result["auth"] == "Bearer secret"
    end

    test "substitutes variables in nested maps" do
      map = %{
        "headers" => %{
          "authorization" => "Bearer {{TOKEN}}",
          "x-api-key" => "{{API_KEY}}"
        }
      }

      variables = %{
        "TOKEN" => "bearer-token",
        "API_KEY" => "api-key-123"
      }

      result = VariableSubstitutor.substitute_map(map, variables)

      assert result["headers"]["authorization"] == "Bearer bearer-token"
      assert result["headers"]["x-api-key"] == "api-key-123"
    end

    test "handles list values" do
      map = %{
        "items" => ["{{ITEM_1}}", "{{ITEM_2}}"]
      }

      variables = %{
        "ITEM_1" => "first",
        "ITEM_2" => "second"
      }

      result = VariableSubstitutor.substitute_map(map, variables)

      assert result["items"] == ["first", "second"]
    end

    test "preserves non-string values" do
      map = %{
        "url" => "{{BASE_URL}}",
        "count" => 42,
        "enabled" => true,
        "ratio" => 3.14
      }

      variables = %{"BASE_URL" => "https://example.com"}

      result = VariableSubstitutor.substitute_map(map, variables)

      assert result["url"] == "https://example.com"
      assert result["count"] == 42
      assert result["enabled"] == true
      assert result["ratio"] == 3.14
    end

    test "handles empty map" do
      result = VariableSubstitutor.substitute_map(%{}, %{"KEY" => "value"})
      assert result == %{}
    end

    test "handles atom keys" do
      map = %{
        url: "{{BASE_URL}}"
      }

      variables = %{"BASE_URL" => "https://example.com"}

      result = VariableSubstitutor.substitute_map(map, variables)

      assert result[:url] == "https://example.com"
    end
  end

  describe "mask_secrets/3" do
    test "masks secret values in string" do
      string = "Authorization: Bearer secret-key-123"
      variables = %{"API_KEY" => "secret-key-123"}
      secret_keys = ["API_KEY"]

      result = VariableSubstitutor.mask_secrets(string, variables, secret_keys)

      assert result == "Authorization: Bearer {{API_KEY}}"
    end

    test "masks multiple secrets" do
      string = "User: admin Password: secretpass Token: token123"

      variables = %{
        "PASSWORD" => "secretpass",
        "TOKEN" => "token123"
      }

      secret_keys = ["PASSWORD", "TOKEN"]

      result = VariableSubstitutor.mask_secrets(string, variables, secret_keys)

      assert result == "User: admin Password: {{PASSWORD}} Token: {{TOKEN}}"
    end

    test "does not mask non-secret values" do
      string = "URL: https://example.com Key: secret123"

      variables = %{
        "BASE_URL" => "https://example.com",
        "API_KEY" => "secret123"
      }

      secret_keys = ["API_KEY"]

      result = VariableSubstitutor.mask_secrets(string, variables, secret_keys)

      assert result == "URL: https://example.com Key: {{API_KEY}}"
    end

    test "handles empty secret_keys" do
      string = "some text with secret123"
      variables = %{"API_KEY" => "secret123"}

      result = VariableSubstitutor.mask_secrets(string, variables, [])

      assert result == "some text with secret123"
    end

    test "handles secret not found in string" do
      string = "no secrets here"
      variables = %{"API_KEY" => "secret123"}
      secret_keys = ["API_KEY"]

      result = VariableSubstitutor.mask_secrets(string, variables, secret_keys)

      assert result == "no secrets here"
    end

    test "handles empty string" do
      result = VariableSubstitutor.mask_secrets("", %{"KEY" => "val"}, ["KEY"])
      assert result == ""
    end
  end

  describe "load_variables/2" do
    setup do
      tenant = ReactiveProxy.TestHelpers.create_tenant()
      {:ok, tenant_id: tenant.id}
    end

    test "returns empty map when no variables exist", %{tenant_id: tenant_id} do
      result = VariableSubstitutor.load_variables(tenant_id, nil)
      assert result == %{}
    end

    test "loads global variables", %{tenant_id: tenant_id} do
      {:ok, _var} =
        ReactiveProxy.Testing.Variable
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
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var} =
        ReactiveProxy.Testing.Variable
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
        ReactiveProxy.Testing.Environment
        |> Ash.Changeset.for_create(:create, %{name: "Production"}, tenant: tenant_id)
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _global_var} =
        ReactiveProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "BASE_URL", value: "https://global.com", is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _env_var} =
        ReactiveProxy.Testing.Variable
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
        ReactiveProxy.Testing.Variable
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
        ReactiveProxy.Testing.Variable
        |> Ash.Changeset.for_create(
          :create,
          %{key: "API_KEY", value: "secret", is_secret: true, is_global: true},
          tenant: tenant_id
        )
        |> Ash.create(tenant: tenant_id, authorize?: false)

      {:ok, _var2} =
        ReactiveProxy.Testing.Variable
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

  describe "validate_all_variables_present/2" do
    test "returns :ok when all variables are present" do
      string = "{{BASE_URL}}/{{VERSION}}"
      variables = %{"BASE_URL" => "https://example.com", "VERSION" => "v1"}

      assert :ok = VariableSubstitutor.validate_all_variables_present(string, variables)
    end

    test "returns error with missing variables" do
      string = "{{BASE_URL}}/{{VERSION}}/{{MISSING}}"
      variables = %{"BASE_URL" => "https://example.com"}

      assert {:error, {:missing_variables, missing}} =
               VariableSubstitutor.validate_all_variables_present(string, variables)

      assert "VERSION" in missing
      assert "MISSING" in missing
    end

    test "returns :ok for string without variables" do
      assert :ok =
               VariableSubstitutor.validate_all_variables_present(
                 "no variables",
                 %{}
               )
    end
  end
end
