defmodule AlterneraProxy.Testing.CompiledMatchingVariablesParityTest do
  @moduledoc """
  Parity between compiled and interpreted matching for conditions that use
  `{{VARIABLE}}` substitution — the compiled module must load and substitute
  variables at runtime exactly like the interpreted matcher (compile-time
  baking would go stale when a variable changes).
  """

  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Testing.{TestMatcher, TestsCompiler, TestsRuntime, VariableSubstitutor}

  setup do
    tenant = AlterneraProxy.TestHelpers.create_tenant()
    VariableSubstitutor.invalidate_cache(tenant.id)
    {:ok, tenant: tenant}
  end

  defp create_variable!(tenant_id, key, value) do
    AlterneraProxy.Testing.Variable
    |> Ash.Changeset.for_create(
      :create,
      %{key: key, value: value, is_global: true, is_secret: false},
      actor: AlterneraProxy.SystemActor.new(),
      tenant: tenant_id
    )
    |> Ash.create!()

    VariableSubstitutor.invalidate_cache(tenant_id)
  end

  defp mock_test(conditions) do
    %{
      "id" => Ecto.UUID.generate(),
      "name" => "variable mock",
      "type" => "mock",
      "enabled" => true,
      "priority" => 100,
      "conditions" => conditions,
      "status_code" => 200,
      "response_headers" => %{},
      "response_text_body" => "ok"
    }
  end

  defp request(host) do
    %{
      method: "GET",
      path: "/api/users",
      host: host,
      headers: %{"host" => host},
      query_string: "",
      query_params: %{},
      scheme: "https",
      port: 443,
      client_ip: "10.0.0.1",
      body: nil
    }
  end

  defp parity(tenant_id, test, req) do
    interpreted =
      TestMatcher.matches?(
        %{
          conditions: test["conditions"],
          tenant_id: tenant_id,
          environment_id: nil
        },
        req
      )

    {:ok, result} =
      TestsCompiler.compile_tests(tenant_id, [test], version: 1, test_type: :mock)

    compiled =
      case TestsRuntime.match_against_module(result.module_name, :mock, tenant_id, req) do
        {:ok, _data, _info} -> true
        {:error, :no_match} -> false
        {:error, :no_host_tests} -> false
        {:fallback, :interpreted} -> flunk("compiled module raised")
      end

    assert compiled == interpreted,
           "compiled=#{compiled} interpreted=#{interpreted} for #{inspect(req)}"

    interpreted
  end

  test "condition with a resolvable variable matches like interpreted", %{tenant: tenant} do
    create_variable!(tenant.id, "API_HOST", "example.com")

    test = mock_test([%{"type" => "host", "operator" => "equals", "value" => "{{API_HOST}}"}])

    assert parity(tenant.id, test, request("example.com")) == true
    assert parity(tenant.id, test, request("other.org")) == false
  end

  test "variable in a url pattern is substituted at match time", %{tenant: tenant} do
    create_variable!(tenant.id, "BASE", "https://example.com/api")

    test = mock_test([%{"type" => "url", "operator" => "starts_with", "pattern" => "{{BASE}}"}])

    assert parity(tenant.id, test, request("example.com")) == true
    assert parity(tenant.id, test, request("other.org")) == false
  end

  test "unresolved variable stays literal and never matches a real host", %{tenant: tenant} do
    test = mock_test([%{"type" => "host", "operator" => "equals", "value" => "{{MISSING_VAR}}"}])

    assert parity(tenant.id, test, request("example.com")) == false
  end
end
