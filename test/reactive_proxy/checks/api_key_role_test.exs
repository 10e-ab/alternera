defmodule ReactiveProxy.Checks.ApiKeyRoleTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Checks.ApiKeyRole

  defp actor_with_api_key(role) do
    %{__metadata__: %{api_key: %{role: role}}}
  end

  defp actor_without_api_key do
    %{__metadata__: %{}}
  end

  defp actor_with_nil_metadata do
    %{__metadata__: nil}
  end

  describe "match?/3" do
    test "returns true when actor has matching role (single role)" do
      actor = actor_with_api_key(:tenant_admin)
      assert ApiKeyRole.match?(actor, %{}, roles: :tenant_admin) == true
    end

    test "returns true when actor role is in allowed list" do
      actor = actor_with_api_key(:test_admin)
      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin, :test_admin]) == true
    end

    test "returns true for log_viewer role when allowed" do
      actor = actor_with_api_key(:log_viewer)

      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin, :test_admin, :log_viewer]) ==
               true
    end

    test "returns false when actor role does not match" do
      actor = actor_with_api_key(:log_viewer)
      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin, :test_admin]) == false
    end

    test "returns true for super_admin regardless of allowed roles" do
      actor = actor_with_api_key(:super_admin)
      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin]) == true
    end

    test "returns true for super_admin even when allowed roles is empty" do
      actor = actor_with_api_key(:super_admin)
      assert ApiKeyRole.match?(actor, %{}, roles: []) == true
    end

    test "returns false when actor has no api_key metadata" do
      actor = actor_without_api_key()
      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "returns false when actor metadata is nil" do
      actor = actor_with_nil_metadata()
      assert ApiKeyRole.match?(actor, %{}, roles: [:tenant_admin]) == false
    end

    test "returns false when actor is nil" do
      assert ApiKeyRole.match?(nil, %{}, roles: [:tenant_admin]) == false
    end
  end

  describe "describe/1" do
    test "returns human-readable string with single role" do
      result = ApiKeyRole.describe(roles: :tenant_admin)
      assert result =~ "tenant_admin"
    end

    test "returns human-readable string listing multiple roles" do
      result = ApiKeyRole.describe(roles: [:tenant_admin, :test_admin])
      assert result =~ "tenant_admin"
      assert result =~ "test_admin"
    end
  end
end
