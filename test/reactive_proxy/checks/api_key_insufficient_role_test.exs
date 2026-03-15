defmodule ReactiveProxy.Checks.ApiKeyInsufficientRoleTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Checks.ApiKeyInsufficientRole

  defp actor_with_api_key(role) do
    %{__metadata__: %{api_key: %{role: role}}}
  end

  defp actor_without_api_key do
    %{__metadata__: %{}}
  end

  describe "match?/3 — returns true (i.e. should forbid) when role is insufficient" do
    test "log_viewer is insufficient when only tenant_admin is allowed" do
      actor = actor_with_api_key(:log_viewer)
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == true
    end

    test "test_admin is insufficient when only tenant_admin is allowed" do
      actor = actor_with_api_key(:test_admin)
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == true
    end

    test "log_viewer is insufficient when tenant_admin or test_admin is required" do
      actor = actor_with_api_key(:log_viewer)

      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin, :test_admin]) ==
               true
    end
  end

  describe "match?/3 — returns false (i.e. should not forbid) when role is sufficient" do
    test "tenant_admin is sufficient for tenant_admin" do
      actor = actor_with_api_key(:tenant_admin)
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "test_admin is sufficient when test_admin is in allowed list" do
      actor = actor_with_api_key(:test_admin)

      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin, :test_admin]) ==
               false
    end

    test "log_viewer is sufficient when log_viewer is in allowed list" do
      actor = actor_with_api_key(:log_viewer)

      assert ApiKeyInsufficientRole.match?(actor, %{},
               roles: [:tenant_admin, :test_admin, :log_viewer]
             ) ==
               false
    end
  end

  describe "match?/3 — super_admin always passes (returns false)" do
    test "super_admin is never forbidden regardless of allowed roles" do
      actor = actor_with_api_key(:super_admin)
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "super_admin passes even with empty roles list" do
      actor = actor_with_api_key(:super_admin)
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: []) == false
    end
  end

  describe "match?/3 — no API key (session user) is never forbidden" do
    test "actor without api_key in metadata returns false" do
      actor = actor_without_api_key()
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "actor with nil metadata returns false" do
      actor = %{__metadata__: nil}
      assert ApiKeyInsufficientRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "nil actor returns false" do
      assert ApiKeyInsufficientRole.match?(nil, %{}, roles: [:tenant_admin]) == false
    end
  end

  describe "describe/1" do
    test "returns human-readable string with single role" do
      result = ApiKeyInsufficientRole.describe(roles: :tenant_admin)
      assert result =~ "tenant_admin"
    end

    test "returns human-readable string listing multiple roles" do
      result = ApiKeyInsufficientRole.describe(roles: [:tenant_admin, :test_admin])
      assert result =~ "tenant_admin"
      assert result =~ "test_admin"
    end
  end
end
