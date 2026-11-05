defmodule AlterneraProxy.Proxy.CallerNetworksTest do
  @moduledoc """
  A proxy user's allowed networks (`Accounts.ProxyUser.allowed_networks`,
  `Proxy.CallerNetworks`) as a second layer over every sign-in method, and
  a reverse site's client address method (`:client_address` in
  `Proxy.ReverseSignIn`), apart from the codecs. The 403 on the wire is in
  `ReverseProxySignInTest`, `ReverseProxyH2Test` and
  `ReverseProxyTenantTokenTest`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.IpBlock
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.CallerNetworks
  alias AlterneraProxy.Proxy.ReverseSignIn
  alias AlterneraProxy.TestHelpers

  setup do
    Authenticator.start_test_instance(self())
    set_licence(true)
    tenant = TestHelpers.create_tenant()
    site_id = Ecto.UUID.generate()

    user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:api_key],
        reverse_site_ids: [site_id]
      })

    key =
      ProxyUserApiKey
      |> Ash.Changeset.for_create(:create, %{
        proxy_user_id: user.id,
        tenant_id: tenant.id,
        name: "key"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok,
     tenant: tenant,
     site_id: site_id,
     user: user,
     key: key.__metadata__.plaintext_key,
     reverse: %{
       site_id: site_id,
       sign_in: :required,
       sign_in_methods: [:api_key],
       api_key_header: nil,
       client_ip: "203.0.113.9"
     }}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp set_networks!(user, networks) do
    user
    |> Ash.Changeset.for_update(:update, %{allowed_networks: networks})
    |> Ash.update!(authorize?: false)
  end

  defp bearer(key), do: [{"authorization", "Bearer " <> key}]

  # An address of the 10.0.0.0/8 block no other test reserves: reserved
  # addresses are unique across the installation.
  defp unique_address do
    n = System.unique_integer([:positive])
    "10.#{rem(div(n, 65_536), 256)}.#{rem(div(n, 256), 256)}.#{rem(n, 256)}"
  end

  describe "IpBlock" do
    test "parses addresses and blocks, IPv4-mapped IPv6 as IPv4, into canonical text" do
      for {entry, canonical} <- [
            {"203.0.113.7/24", "203.0.113.0/24"},
            {" 10.0.0.1 ", "10.0.0.1"},
            {"10.0.0.1/32", "10.0.0.1"},
            {"2001:DB8::1/32", "2001:db8::/32"},
            {"::ffff:10.1.2.3", "10.1.2.3"},
            {"::ffff:10.1.2.3/104", "10.0.0.0/8"},
            {"::ffff:10.1.2.3/128", "10.1.2.3"},
            {"0.0.0.0/0", "0.0.0.0/0"}
          ] do
        assert {:ok, block} = IpBlock.parse(entry)
        assert IpBlock.to_string(block) == canonical
      end

      assert {:error, _} = IpBlock.parse("10.0.0.1/33")
      assert {:error, _} = IpBlock.parse("2001:db8::/129")
      assert {:error, _} = IpBlock.parse("example.com")
      assert {:error, _} = IpBlock.parse("10.0.0.0/x")
      assert {:error, _} = IpBlock.parse("10.0.0.0/+8")
      assert {:error, _} = IpBlock.parse("10.0.0.0/")
      assert {:error, _} = IpBlock.parse("::ffff:10.0.0.0/8")
      assert {:error, _} = IpBlock.parse("::ffff:10.0.0.0/129")
    end

    test "matches an address in a block, by either IP version's form" do
      {:ok, v4} = IpBlock.parse("203.0.113.0/24")
      {:ok, v6} = IpBlock.parse("2001:db8::/32")

      assert IpBlock.member?("203.0.113.200", [v4])
      assert IpBlock.member?("::ffff:203.0.113.200", [v4])
      assert IpBlock.member?({203, 0, 113, 1}, [v4])
      refute IpBlock.member?("203.0.114.1", [v4])
      assert IpBlock.member?("2001:db8:1::5", [v4, v6])
      refute IpBlock.member?("2001:db9::5", [v4, v6])
      refute IpBlock.member?("unknown", [v4])
      refute IpBlock.member?(nil, [v4])
    end
  end

  describe "allowed_networks on a proxy user" do
    test "is stored canonical and without duplicates", ctx do
      user = set_networks!(ctx.user, ["203.0.113.7/24", "203.0.113.0/24", "10.0.0.1/32"])
      assert user.allowed_networks == ["203.0.113.0/24", "10.0.0.1"]
    end

    test "refuses an entry that is not an address or a block, naming it", ctx do
      assert {:error, error} =
               ctx.user
               |> Ash.Changeset.for_update(:update, %{allowed_networks: ["10.0.0.0/8", "office"]})
               |> Ash.update(authorize?: false)

      assert Exception.message(error) =~ ~s("office" is not an IP address or CIDR block)
    end

    test "needs the client_auth licence to set, not to clear", ctx do
      admin = TestHelpers.create_user()
      TestHelpers.create_membership(admin, ctx.tenant, "tenant_admin")
      user = set_networks!(ctx.user, ["10.0.0.0/8"])
      set_licence(false)

      update = fn networks ->
        user
        |> Ash.Changeset.for_update(:update, %{allowed_networks: networks},
          actor: admin,
          tenant: ctx.tenant.id
        )
        |> Ash.update(actor: admin, tenant: ctx.tenant.id)
      end

      assert {:error, %Ash.Error.Forbidden{}} = update.(["192.0.2.0/24"])
      assert {:ok, %ProxyUser{allowed_networks: []}} = update.([])
    end
  end

  describe "at a reverse site" do
    test "a user with no networks signs in from anywhere", ctx do
      assert {:signed_in, %{proxy_user_id: id}, _} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert id == ctx.user.id
    end

    test "a key signs in from inside the networks and is forbidden from outside", ctx do
      set_networks!(ctx.user, ["203.0.113.0/24", "2001:db8::/32"])

      assert {:signed_in, _, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      outside = %{ctx.reverse | client_ip: "198.51.100.4"}
      assert {:forbidden, detail} = ReverseSignIn.check(outside, bearer(ctx.key), ctx.tenant.id)
      assert detail =~ "198.51.100.4 is outside the proxy user's allowed networks"

      no_address = Map.delete(ctx.reverse, :client_ip)
      assert {:forbidden, _} = ReverseSignIn.check(no_address, bearer(ctx.key), ctx.tenant.id)
    end

    test "a change to the networks applies on the next request", ctx do
      user = set_networks!(ctx.user, ["198.51.100.0/24"])
      assert {:forbidden, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      set_networks!(user, [])
      assert {:signed_in, _, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
    end

    test "a key that fails is still a failure, not a forbidden source", ctx do
      set_networks!(ctx.user, ["198.51.100.0/24"])

      assert {:failed, _} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key <> "x"), ctx.tenant.id)
    end

    test "CallerNetworks.check/2 has nothing to check for a caller with no proxy user" do
      assert :ok = CallerNetworks.check(nil, "198.51.100.4")
    end
  end

  describe "the client address method" do
    setup ctx do
      address = unique_address()

      by_address =
        TestHelpers.create_proxy_user(ctx.tenant, %{
          auth_methods: [:ip],
          reverse_site_ids: [ctx.site_id]
        })

      TestHelpers.create_proxy_ip(by_address, ctx.tenant, address)

      %{
        address: address,
        by_address: by_address,
        reverse: %{
          ctx.reverse
          | sign_in_methods: [:api_key, :client_address],
            client_ip: address
        }
      }
    end

    test "signs a caller that presents nothing in as the user that reserved the address", ctx do
      assert {:signed_in, identity, []} = ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)
      assert identity.method == :client_address
      assert identity.proxy_user_id == ctx.by_address.id
    end

    test "is not looked at where the site does not accept it", ctx do
      reverse = %{ctx.reverse | sign_in_methods: [:api_key]}
      assert {:refuse, _} = ReverseSignIn.check(reverse, [], ctx.tenant.id)
    end

    test "a presented credential names the caller, and one that fails is refused", ctx do
      assert {:signed_in, %{method: :api_key, proxy_user_id: id}, _} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert id == ctx.user.id

      assert {:failed, _} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key <> "x"), ctx.tenant.id)
    end

    test "an address nobody reserved is no credential", ctx do
      reverse = %{ctx.reverse | client_ip: unique_address()}
      assert {:refuse, detail} = ReverseSignIn.check(reverse, [], ctx.tenant.id)
      assert detail =~ "no credential"
      assert :anonymous = ReverseSignIn.check(%{reverse | sign_in: :optional}, [], ctx.tenant.id)
    end

    test "does not sign in a user that needs more than its address here, or not allowed here",
         ctx do
      # A password is no method of this door, so under :all the address is
      # everything a reverse site can ask of this user.
      ctx.by_address
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:ip, :password], auth_match: :all})
      |> Ash.update!(authorize?: false)

      assert {:signed_in, %{method: :client_address}, _} =
               ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)

      ctx.by_address
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:ip, :api_key], auth_match: :all})
      |> Ash.update!(authorize?: false)

      assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)

      ctx.by_address
      |> Ash.Changeset.for_update(:update, %{
        auth_methods: [:ip],
        auth_match: :any,
        reverse_site_ids: []
      })
      |> Ash.update!(authorize?: false)

      assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)
    end

    test "does not sign in at another tenant's site", ctx do
      other = TestHelpers.create_tenant()
      assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, [], other.id)
    end

    test "adds no challenge to the 401", ctx do
      assert ReverseSignIn.www_authenticate(%{ctx.reverse | sign_in_methods: [:client_address]}) ==
               ~s(Bearer realm="api")

      assert ReverseSignIn.www_authenticate(ctx.reverse) == ~s(Bearer realm="api")
    end
  end

  describe "the user's own methods at a reverse site" do
    setup ctx do
      address = unique_address()
      TestHelpers.create_proxy_ip(ctx.user, ctx.tenant, address)

      %{
        address: address,
        reverse: %{
          ctx.reverse
          | sign_in_methods: [:api_key, :client_address],
            client_ip: address
        }
      }
    end

    defp set_methods!(user, methods, match) do
      user
      |> Ash.Changeset.for_update(:update, %{auth_methods: methods, auth_match: match})
      |> Ash.update!(authorize?: false)
    end

    test "a key of a user that does not sign in with keys is refused as a failure", ctx do
      set_methods!(ctx.user, [:password], :any)

      assert {:failed, detail} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
      assert detail =~ "does not sign in with api key"
    end

    test "under all, a key signs in only from one of the user's addresses", ctx do
      set_methods!(ctx.user, [:api_key, :ip], :all)

      assert {:signed_in, %{method: :api_key}, _} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      elsewhere = %{ctx.reverse | client_ip: unique_address()}
      assert {:refuse, detail} = ReverseSignIn.check(elsewhere, bearer(ctx.key), ctx.tenant.id)
      assert detail =~ "missing one of its IP addresses"

      # The address alone is not enough either: the key is missing.
      assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)
    end

    test "under all, the address proof needs a site that accepts the client address", ctx do
      set_methods!(ctx.user, [:api_key, :ip], :all)
      reverse = %{ctx.reverse | sign_in_methods: [:api_key]}

      assert {:refuse, detail} = ReverseSignIn.check(reverse, bearer(ctx.key), ctx.tenant.id)
      assert detail =~ "missing one of its IP addresses"
    end

    test "under all, methods only the forward port checks ask nothing here", ctx do
      set_methods!(ctx.user, [:api_key, :password], :all)

      assert {:signed_in, _, _} =
               ReverseSignIn.check(
                 %{ctx.reverse | client_ip: unique_address()},
                 bearer(ctx.key),
                 ctx.tenant.id
               )
    end

    test "a header that holds no credential keeps the address from signing in", ctx do
      set_methods!(ctx.user, [:api_key, :ip], :any)

      assert {:signed_in, %{method: :client_address}, _} =
               ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)

      for headers <- [[{"authorization", "Bearer wrong"}], [{"authorization", "Basic eDp5"}]] do
        assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, headers, ctx.tenant.id)
      end
    end
  end

  describe "at the forward port" do
    test "a password signs in from inside the networks and is refused from outside", ctx do
      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{
          auth_methods: [:password],
          allowed_networks: ["203.0.113.0/24"]
        })

      password = user.__metadata__.plaintext_password

      headers = %{
        "proxy-authorization" => "Basic " <> Base.encode64("#{user.username}:#{password}")
      }

      assert {:ok, id, _info} = Authenticator.authenticate(headers, "203.0.113.50")
      assert id == user.id

      assert {:error, :source_not_allowed} = Authenticator.authenticate(headers, "198.51.100.4")
    end

    test "a reserved address outside the user's own networks is refused", ctx do
      address = unique_address()

      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{
          auth_methods: [:ip],
          allowed_networks: ["203.0.113.0/24"]
        })

      TestHelpers.create_proxy_ip(user, ctx.tenant, address)

      assert {:error, :source_not_allowed} = Authenticator.authenticate(%{}, address)

      set_networks!(user, ["10.0.0.0/8"])
      assert {:ok, id, _info} = Authenticator.authenticate(%{}, address)
      assert id == user.id
    end
  end
end
