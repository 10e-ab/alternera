defmodule Alternera.Proxy.ApiKeySignInTest do
  @moduledoc """
  API keys (`Accounts.ClientApiKey`) and the sign-in answer for a reverse
  site's policy (`Proxy.ApiKeySignIn`), apart from the codecs: how a key is
  read, what makes one sign in under the site's policy (`Proxy.ReverseSignIn`),
  and revocation through the cache.
  """
  use Alternera.DataCase, async: true

  alias Alternera.Accounts.ClientApiKey
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.ReverseSignIn
  alias Alternera.TestHelpers

  setup do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user()
    TestHelpers.create_membership(admin, tenant, "tenant_admin")

    site_id = Ecto.UUID.generate()

    user =
      TestHelpers.create_client(tenant, %{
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

  defp create_key!(user, tenant, actor, attrs \\ %{}) do
    {:ok, key} = create_key(user, tenant, actor, attrs)
    key
  end

  defp create_key(user, tenant, actor, attrs) do
    ClientApiKey
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(%{client_id: user.id, tenant_id: tenant.id, name: "key"}, attrs),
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
      assert String.starts_with?(ctx.key, ClientApiKey.key_prefix())
      assert byte_size(ctx.key) == byte_size(ClientApiKey.key_prefix()) + 32
      assert ctx.key_record.key_hash == ClientApiKey.hash(ctx.key)
      assert String.starts_with?(ctx.key, ctx.key_record.key_hint)
    end
  end

  describe "check/3" do
    test "an open site, or no site, never reads a key", ctx do
      assert ReverseSignIn.check(nil, bearer(ctx.key), ctx.tenant.id) == :open

      assert ReverseSignIn.check(%{ctx.reverse | sign_in: :open}, bearer(ctx.key), ctx.tenant.id) ==
               :open
    end

    test "a key signs in as its client", ctx do
      assert {:signed_in, identity, ["authorization"]} =
               ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

      assert identity.method == :api_key
      assert identity.client_id == ctx.user.id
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

    test "an inactive client refuses its keys", ctx do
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

  test "strip_key_header/2 drops every copy of the site's key header and nothing else", ctx do
    reverse = Map.put(ctx.reverse, :api_key_header, "x-forwarded-key")

    headers = [
      {"x-forwarded-key", "first"},
      {"x-original-url", "/admin"},
      {"x-forwarded-key", "second"}
    ]

    assert ReverseSignIn.strip_key_header(reverse, headers) == [{"x-original-url", "/admin"}]
    # The default key header, Authorization, is none of the dropped family.
    assert ReverseSignIn.strip_key_header(ctx.reverse, headers) == headers
  end

  describe "the lookup gate of a blocked address (check_blocked/4)" do
    # A drop anywhere in the table (another async test's write) while the
    # key is read throws away the row it stores (`TtlCache`'s generation),
    # so the key is read until its row stays. Once there, only a drop that
    # matches this client removes it.
    defp cache_key!(ctx) do
      Enum.find_value(1..20, fn _attempt ->
        assert {:signed_in, _identity, _drop} =
                 ReverseSignIn.check(ctx.reverse, bearer(ctx.key), ctx.tenant.id)

        :ets.member(:proxy_api_key_sign_in, ClientApiKey.hash(ctx.key))
      end) || flunk("the key never stayed in the cache")
    end

    test "a key not yet cached is not read when the gate refuses", ctx do
      gated = Map.put(ctx.reverse, :key_lookup_gate, fn -> false end)

      assert {:failed, _detail} = ReverseSignIn.check(gated, bearer(ctx.key), ctx.tenant.id)
    end

    test "a cached key signs in whatever the gate says", ctx do
      cache_key!(ctx)

      gated = Map.put(ctx.reverse, :key_lookup_gate, fn -> false end)

      assert {:signed_in, identity, _drop} =
               ReverseSignIn.check(gated, bearer(ctx.key), ctx.tenant.id)

      assert identity.client_id == ctx.user.id
    end

    test "a key that signed in before is read again past its TTL without asking", ctx do
      cache_key!(ctx)

      # The entry's TTL runs out; its row stays until a write drops it.
      true = :ets.update_element(:proxy_api_key_sign_in, ClientApiKey.hash(ctx.key), {3, 0})

      test_pid = self()

      gated =
        Map.put(ctx.reverse, :key_lookup_gate, fn ->
          send(test_pid, :gate_asked)
          false
        end)

      assert {:signed_in, _identity, _drop} =
               ReverseSignIn.check(gated, bearer(ctx.key), ctx.tenant.id)

      refute_received :gate_asked
    end

    test "check_blocked/4 answers :blocked for a bad key and signs a good one in", ctx do
      limiter_key = AuthRateLimiter.site_key(ctx.reverse.site_id, "192.0.2.10")

      assert ReverseSignIn.check_blocked(
               ctx.reverse,
               bearer("alternera_ck_nope"),
               ctx.tenant.id,
               limiter_key
             ) ==
               :blocked

      assert {:signed_in, _identity, _drop} =
               ReverseSignIn.check_blocked(
                 ctx.reverse,
                 bearer(ctx.key),
                 ctx.tenant.id,
                 limiter_key
               )
    end
  end
end
