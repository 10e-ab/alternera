defmodule AlterneraProxy.Proxy.ApiKeySignInTest do
  @moduledoc """
  API keys (`Accounts.ProxyUserApiKey`) and the sign-in answer for a reverse
  site's policy (`Proxy.ApiKeySignIn`), apart from the codecs: how a key is
  read, what makes one sign in under the site's policy (`Proxy.ReverseSignIn`), revocation through the cache, and the
  `client_auth` licence over writing keys and policies.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.ProxyUserApiKey
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSignIn
  alias AlterneraProxy.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")
    set_licence(true)

    site_id = Ecto.UUID.generate()

    user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:api_key],
        reverse_site_ids: [site_id]
      })

    key = create_key!(user, tenant, admin)

    {:ok,
     tenant: tenant,
     admin: admin,
     user: user,
     key_record: key,
     key: key.__metadata__.plaintext_key,
     reverse: %{site_id: site_id, sign_in: :required, api_key_header: nil}}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp create_key!(user, tenant, actor, attrs \\ %{}) do
    {:ok, key} = create_key(user, tenant, actor, attrs)
    key
  end

  defp create_key(user, tenant, actor, attrs \\ %{}) do
    ProxyUserApiKey
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{proxy_user_id: user.id, tenant_id: tenant.id, name: "key"}, attrs),
      actor: actor,
      tenant: tenant.id
    )
    |> Ash.create(actor: actor, tenant: tenant.id)
  end

  defp update_key(key, actor, tenant, attrs) do
    key
    |> Ash.Changeset.for_update(:update, attrs, actor: actor, tenant: tenant.id)
    |> Ash.update(actor: actor, tenant: tenant.id)
  end

  defp bearer(key), do: [{"authorization", "Bearer " <> key}]

  describe "a minted key" do
    test "carries the prefix, is stored as its hash, and shows its first characters", ctx do
      assert String.starts_with?(ctx.key, ProxyUserApiKey.key_prefix())
      assert byte_size(ctx.key) == byte_size(ProxyUserApiKey.key_prefix()) + 32
      assert ctx.key_record.key_hash == ProxyUserApiKey.hash(ctx.key)
      assert String.starts_with?(ctx.key, ctx.key_record.key_hint)
    end
  end

  describe "check/3" do
    test "an open site, or no site, never reads a key", ctx do
      assert ReverseSignIn.check(nil, bearer(ctx.key), ctx.tenant.id) == :open

      assert ReverseSignIn.check(%{ctx.reverse | sign_in: :open}, bearer(ctx.key), ctx.tenant.id) ==
               :open
    end

    test "a key signs in as its proxy user", ctx do
      assert {:signed_in, identity, ["authorization"]} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert identity.method == :api_key
      assert identity.proxy_user_id == ctx.user.id
      assert identity.api_key_id == ctx.key_record.id
    end

    test "the Bearer scheme in any case, from Authorization only", ctx do
      assert {:signed_in, _, _} =
               ReverseSignIn.check(
                 ctx.reverse,
                 [{"authorization", "bearer " <> ctx.key}],
                 ctx.tenant.id
               )

      assert {:refuse, _} =
               ReverseSignIn.check(ctx.reverse, [{"api-key", ctx.key}], ctx.tenant.id)

      assert {:refuse, _} =
               ReverseSignIn.check(
                 ctx.reverse,
                 [{"authorization", "Basic " <> ctx.key}],
                 ctx.tenant.id
               )
    end

    test "a site's own header", ctx do
      reverse = %{ctx.reverse | api_key_header: "api-key"}

      assert {:signed_in, _, ["api-key"]} =
               ReverseSignIn.check(reverse, [{"api-key", ctx.key}], ctx.tenant.id)

      assert {:refuse, _} = ReverseSignIn.check(reverse, bearer(ctx.key), ctx.tenant.id)
    end

    test "optional: no key, or another credential, is anonymous", ctx do
      reverse = %{ctx.reverse | sign_in: :optional}

      assert ReverseSignIn.check(reverse, [], ctx.tenant.id) == :anonymous
      assert ReverseSignIn.check(reverse, bearer("upstream-token"), ctx.tenant.id) == :anonymous
      assert {:failed, _} = ReverseSignIn.check(reverse, bearer(ctx.key <> "x"), ctx.tenant.id)
    end

    test "another tenant's site refuses the key", ctx do
      other = TestHelpers.create_tenant()
      assert {:failed, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), other.id)
    end

    test "a site the user may not sign in at refuses it, all sites accepts it", ctx do
      elsewhere = %{ctx.reverse | site_id: Ecto.UUID.generate()}
      assert {:failed, _} = ReverseSignIn.check(elsewhere, bearer(ctx.key), ctx.tenant.id)

      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:update, %{all_reverse_sites: true},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )
        |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)

      assert {:signed_in, _, _} = ReverseSignIn.check(elsewhere, bearer(ctx.key), ctx.tenant.id)
    end

    test "turning a key off applies on the next request", ctx do
      assert {:signed_in, _, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert {:ok, _} = update_key(ctx.key_record, ctx.admin, ctx.tenant, %{active: false})
      assert {:failed, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
    end

    test "deleting a key applies on the next request", ctx do
      assert {:signed_in, _, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert :ok = Ash.destroy(ctx.key_record, actor: ctx.admin, tenant: ctx.tenant.id)
      assert {:failed, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
    end

    test "an inactive proxy user refuses its keys", ctx do
      {:ok, _} =
        ctx.user
        |> Ash.Changeset.for_update(:update, %{active: false},
          actor: ctx.admin,
          tenant: ctx.tenant.id
        )
        |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)

      assert {:failed, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
    end

    test "an expired key is refused", ctx do
      key =
        create_key!(ctx.user, ctx.tenant, ctx.admin, %{
          expires_at: DateTime.add(DateTime.utc_now(), -1, :second)
        })

      assert {:failed, _} =
               ReverseSignIn.check(
                 ctx.reverse,
                 bearer(key.__metadata__.plaintext_key),
                 ctx.tenant.id
               )
    end
  end

  test "strip_credentials/2 drops a presented key and leaves another credential", ctx do
    assert ReverseSignIn.strip_credentials(ctx.reverse, bearer(ctx.key) ++ [{"accept", "*/*"}]) ==
             [{"accept", "*/*"}]

    assert ReverseSignIn.strip_credentials(ctx.reverse, bearer("other")) == bearer("other")
  end

  describe "the client_auth licence" do
    setup do
      set_licence(false)
      :ok
    end

    test "is needed to create a key", ctx do
      assert {:error, %Ash.Error.Forbidden{}} = create_key(ctx.user, ctx.tenant, ctx.admin)
    end

    test "is not needed to turn a key off", ctx do
      assert {:ok, %{active: false}} =
               update_key(ctx.key_record, ctx.admin, ctx.tenant, %{active: false})
    end

    test "is needed to change where a proxy user may sign in", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               ctx.user
               |> Ash.Changeset.for_update(:update, %{all_reverse_sites: true},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )
               |> Ash.update(actor: ctx.admin, tenant: ctx.tenant.id)
    end

    test "is not needed to obey a stored policy", ctx do
      assert {:refuse, _} = ReverseSignIn.check(ctx.reverse, [], ctx.tenant.id)
      assert {:signed_in, _, _} = ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)
    end
  end
end
