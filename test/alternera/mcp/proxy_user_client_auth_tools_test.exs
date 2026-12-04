defmodule Alternera.Mcp.ProxyUserClientAuthToolsTest do
  @moduledoc """
  The client-auth parts of the proxy-user MCP tools: groups, where a user's
  API keys sign in, a user with no forward methods, and the API-key tools.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias Alternera.Mcp.AdminTools
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.TestHelpers

  setup do
    tenant = create_tenant(%{})
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp run(action, args, tenant, actor) do
    AdminTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "create sets groups, sites and reverse-only methods", %{tenant: tenant, actor: actor} do
    site_id = Ecto.UUID.generate()

    assert {:ok, user} =
             run(
               :create_proxy_user,
               %{
                 display_name: "api client",
                 auth_methods: [:api_key],
                 groups: ["partners"],
                 reverse_site_ids: [site_id]
               },
               tenant,
               actor
             )

    assert user.auth_methods == ["api_key"]
    assert user.groups == ["partners"]
    assert user.reverse_site_ids == [site_id]
    assert user.all_reverse_sites == false
  end

  test "an API key is minted, listed without the key, turned off and deleted", %{
    tenant: tenant,
    actor: actor
  } do
    site_id = Ecto.UUID.generate()
    user = create_proxy_user(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})
    reverse = %{site_id: site_id, sign_in: :required, api_key_header: nil}

    assert {:ok, %{key: key, id: key_id, key_hint: hint}} =
             run(:create_proxy_user_api_key, %{proxy_user_id: user.id, name: "ci"}, tenant, actor)

    assert String.starts_with?(key, hint)
    bearer = [{"authorization", "Bearer " <> key}]
    assert {:signed_in, _, _} = ReverseSignIn.check(reverse, bearer, tenant.id)

    assert {:ok, %{count: 1, api_keys: [listed]}} =
             run(:list_proxy_user_api_keys, %{proxy_user_id: user.id}, tenant, actor)

    refute Map.has_key?(listed, :key)
    refute inspect(listed) =~ key

    assert {:ok, %{active: false}} =
             run(:update_proxy_user_api_key, %{api_key_id: key_id, active: false}, tenant, actor)

    assert {:failed, _} = ReverseSignIn.check(reverse, bearer, tenant.id)

    assert {:ok, %{deleted: true}} =
             run(:delete_proxy_user_api_key, %{api_key_id: key_id}, tenant, actor)

    assert {:ok, %{count: 0}} =
             run(:list_proxy_user_api_keys, %{proxy_user_id: user.id}, tenant, actor)
  end
end
