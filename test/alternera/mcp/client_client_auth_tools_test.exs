defmodule Alternera.Mcp.ClientClientAuthToolsTest do
  @moduledoc """
  The client-auth parts of the client MCP tools: groups, where a user's
  API keys sign in, a user with no forward methods, and the API-key tools.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers, only: [create_tenant: 1, create_client: 2]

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
               :create_client,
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

  test "an existing client ID and secret is added and signs in, the secret never returned", %{
    tenant: tenant,
    actor: actor
  } do
    site_id = Ecto.UUID.generate()
    user = create_client(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})
    secret = "s3cr3t-of-the-old-platform"
    args = %{client_id: user.id, name: "orders", existing_client_id: "orders-app"}

    assert {:error, error} =
             run(:add_client_secret, Map.put(args, :secret, "too-short"), tenant, actor)

    refute inspect(error) =~ "too-short"

    assert {:ok, added} =
             run(:add_client_secret, Map.put(args, :secret, secret), tenant, actor)

    assert added.existing_client_id == "orders-app"
    refute inspect(added) =~ secret

    reverse = %{site_id: site_id, sign_in: :required, sign_in_methods: [:client_secret]}
    headers = [{"client-id", "orders-app"}, {"client-secret", secret}]
    assert {:signed_in, _, _} = ReverseSignIn.check(reverse, headers, tenant.id)
  end

  test "an API key is minted, listed without the key, turned off and deleted", %{
    tenant: tenant,
    actor: actor
  } do
    site_id = Ecto.UUID.generate()
    user = create_client(tenant, %{auth_methods: [:api_key], reverse_site_ids: [site_id]})
    reverse = %{site_id: site_id, sign_in: :required, api_key_header: nil}

    assert {:ok, %{key: key, id: key_id, key_hint: hint}} =
             run(:create_client_api_key, %{client_id: user.id, name: "ci"}, tenant, actor)

    assert String.starts_with?(key, hint)
    bearer = [{"authorization", "Bearer " <> key}]
    assert {:signed_in, _, _} = ReverseSignIn.check(reverse, bearer, tenant.id)

    assert {:ok, %{count: 1, api_keys: [listed]}} =
             run(:list_client_api_keys, %{client_id: user.id}, tenant, actor)

    refute Map.has_key?(listed, :key)
    refute inspect(listed) =~ key

    assert {:ok, %{active: false}} =
             run(:update_client_api_key, %{api_key_id: key_id, active: false}, tenant, actor)

    assert {:failed, _} = ReverseSignIn.check(reverse, bearer, tenant.id)

    assert {:ok, %{deleted: true}} =
             run(:delete_client_api_key, %{api_key_id: key_id}, tenant, actor)

    assert {:ok, %{count: 0}} =
             run(:list_client_api_keys, %{client_id: user.id}, tenant, actor)
  end
end
