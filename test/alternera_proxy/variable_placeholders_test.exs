defmodule AlterneraProxy.VariablePlaceholdersTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.VariablePlaceholders

  describe "extract_variables/1" do
    test "extracts single variable from string" do
      assert ["API_KEY"] = VariablePlaceholders.extract_variables("Bearer {{API_KEY}}")
    end

    test "extracts multiple variables from string" do
      string = "{{BASE_URL}}/{{VERSION}}/users/{{USER_ID}}"
      result = VariablePlaceholders.extract_variables(string)

      assert "BASE_URL" in result
      assert "VERSION" in result
      assert "USER_ID" in result
      assert length(result) == 3
    end

    test "returns empty list for string without variables" do
      assert [] = VariablePlaceholders.extract_variables("no variables here")
    end

    test "handles empty string" do
      assert [] = VariablePlaceholders.extract_variables("")
    end

    test "handles variable with underscores and numbers" do
      assert ["MY_VAR_123"] = VariablePlaceholders.extract_variables("{{MY_VAR_123}}")
    end

    test "extracts duplicates only once" do
      string = "{{API_KEY}} and {{API_KEY}}"
      result = VariablePlaceholders.extract_variables(string)

      assert result == ["API_KEY"]
    end

    test "handles variable patterns with valid characters" do
      assert ["ABC_DEF_123"] = VariablePlaceholders.extract_variables("{{ABC_DEF_123}}")
    end

    test "ignores invalid variable patterns" do
      # lowercase not allowed per contract
      assert [] = VariablePlaceholders.extract_variables("{{invalid}}")
      # spaces not allowed
      assert [] = VariablePlaceholders.extract_variables("{{INVALID KEY}}")
      # dashes not allowed
      assert [] = VariablePlaceholders.extract_variables("{{INVALID-KEY}}")
    end
  end

  describe "substitute/2" do
    test "replaces single variable with value" do
      variables = %{"API_KEY" => "secret-123"}

      result = VariablePlaceholders.substitute("Bearer {{API_KEY}}", variables)

      assert result == "Bearer secret-123"
    end

    test "replaces multiple variables" do
      variables = %{
        "BASE_URL" => "https://api.example.com",
        "VERSION" => "v2"
      }

      result = VariablePlaceholders.substitute("{{BASE_URL}}/{{VERSION}}/users", variables)

      assert result == "https://api.example.com/v2/users"
    end

    test "leaves unmatched variables unchanged" do
      variables = %{"API_KEY" => "secret"}

      result = VariablePlaceholders.substitute("{{API_KEY}} and {{MISSING}}", variables)

      assert result == "secret and {{MISSING}}"
    end

    test "handles string without variables" do
      variables = %{"API_KEY" => "secret"}

      result = VariablePlaceholders.substitute("no variables", variables)

      assert result == "no variables"
    end

    test "handles empty string" do
      variables = %{"API_KEY" => "secret"}

      result = VariablePlaceholders.substitute("", variables)

      assert result == ""
    end

    test "handles empty variables map" do
      result = VariablePlaceholders.substitute("{{API_KEY}}", %{})

      assert result == "{{API_KEY}}"
    end

    test "handles multiple occurrences of same variable" do
      variables = %{"TOKEN" => "abc123"}

      result = VariablePlaceholders.substitute("{{TOKEN}}-{{TOKEN}}", variables)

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

      result = VariablePlaceholders.substitute_map(map, variables)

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

      result = VariablePlaceholders.substitute_map(map, variables)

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

      result = VariablePlaceholders.substitute_map(map, variables)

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

      result = VariablePlaceholders.substitute_map(map, variables)

      assert result["url"] == "https://example.com"
      assert result["count"] == 42
      assert result["enabled"] == true
      assert result["ratio"] == 3.14
    end

    test "handles empty map" do
      result = VariablePlaceholders.substitute_map(%{}, %{"KEY" => "value"})
      assert result == %{}
    end

    test "handles atom keys" do
      map = %{
        url: "{{BASE_URL}}"
      }

      variables = %{"BASE_URL" => "https://example.com"}

      result = VariablePlaceholders.substitute_map(map, variables)

      assert result[:url] == "https://example.com"
    end
  end
end
