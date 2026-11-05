defmodule AlterneraProxy.Mcp.ProxyUserClientAuthToolsTest do
  @moduledoc """
  The client-auth parts of the proxy-user MCP tools: groups, where a user's
  API keys sign in, a user with no forward methods, and the API-key tools.
  The tools run without authorization, so the `client_auth` licence is
  checked by the tools themselves (`AdminTools.client_auth_gate/2`).
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1, create_proxy_user: 2]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.Proxy.ReverseSignIn
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant(%{})
    set_licence(true)
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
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

  describe "without the client_auth licence" do
    setup do
      set_licence(false)
      :ok
    end

    test "create refuses groups, sites, and reverse-only methods", %{tenant: tenant, actor: actor} do
      for args <- [
            %{groups: ["partners"]},
            %{all_reverse_sites: true},
            %{reverse_site_ids: [Ecto.UUID.generate()]},
            %{auth_methods: [:api_key]},
            %{auth_methods: [:password, :jwt]}
          ] do
        assert {:error, error} =
                 run(:create_proxy_user, Map.put(args, :display_name, "x"), tenant, actor)

        assert inspect(error) =~ "client_auth"
      end
    end

    test "update refuses setting them and lets them be cleared", %{tenant: tenant, actor: actor} do
      user = create_proxy_user(tenant, %{groups: ["partners"], all_reverse_sites: true})

      assert {:error, _} =
               run(:update_proxy_user, %{proxy_user_id: user.id, groups: ["ops"]}, tenant, actor)

      assert {:ok, %{groups: [], all_reverse_sites: false}} =
               run(
                 :update_proxy_user,
                 %{proxy_user_id: user.id, groups: [], all_reverse_sites: false},
                 tenant,
                 actor
               )
    end

    test "update leaves an unrelated field free", %{tenant: tenant, actor: actor} do
      user = create_proxy_user(tenant, %{groups: ["partners"]})

      assert {:ok, %{display_name: "renamed", groups: ["partners"]}} =
               run(
                 :update_proxy_user,
                 %{proxy_user_id: user.id, display_name: "renamed", groups: ["partners"]},
                 tenant,
                 actor
               )
    end

    test "creating an API key is refused", %{tenant: tenant, actor: actor} do
      user = create_proxy_user(tenant, %{})

      assert {:error, error} =
               run(
                 :create_proxy_user_api_key,
                 %{proxy_user_id: user.id, name: "k"},
                 tenant,
                 actor
               )

      assert inspect(error) =~ "client_auth"
    end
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

    set_licence(false)

    assert {:ok, %{active: false}} =
             run(:update_proxy_user_api_key, %{api_key_id: key_id, active: false}, tenant, actor)

    assert {:failed, _} = ReverseSignIn.check(reverse, bearer, tenant.id)

    assert {:ok, %{deleted: true}} =
             run(:delete_proxy_user_api_key, %{api_key_id: key_id}, tenant, actor)

    assert {:ok, %{count: 0}} =
             run(:list_proxy_user_api_keys, %{proxy_user_id: user.id}, tenant, actor)
  end
end
