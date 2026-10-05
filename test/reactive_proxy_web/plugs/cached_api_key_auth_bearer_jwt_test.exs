defmodule ReactiveProxyWeb.Plugs.CachedApiKeyAuthBearerJwtTest do
  @moduledoc """
  The api key strategy and ordinary JWT bearer auth share the `"Bearer "`
  header prefix, so in the `:api` pipeline — where `:load_from_bearer` runs
  first — every JWT also reaches `CachedApiKeyAuth` as an api key candidate.

  `CachedApiKeyAuth` used to cache whenever `:current_user` was set after
  `ApiKeyPlug.call/2`, without checking who had set it. For a JWT request the
  assign was already there from `:load_from_bearer`, so the JWT string itself
  was stored in the api key cache. Replaying it then short-circuited straight
  to `Ash.PlugHelpers.set_actor/2`, never re-running
  `AshAuthentication.Jwt.verify/2` — which kept revoked and expired tokens
  authenticating for the rest of `api_key_cache_ttl_ms` (60s by default) on
  every route behind the `:api` pipeline.

  These tests run at the default TTL on purpose: the point is that revocation
  bites on the very next request, with no TTL shortened to make it pass.

  `async: false`, because the cache table is global and lazily created by
  whichever process first authenticates a key: a concurrent test's owner
  exiting deletes the table mid-test, which both breaks the "still cached"
  assertion and makes the "not cached" one pass vacuously. Running serially
  and creating the table here keeps it alive for the whole test.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  alias ReactiveProxy.Accounts.User
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxyWeb.Plugs.CachedApiKeyAuth

  @table :mcp_api_key_cache

  @path "/api/json/users/search"

  setup do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])
    end

    tenant = TestHelpers.create_tenant()
    # create_user/1 with current_tenant_id also creates the membership.
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    {:ok, jwt, _claims} = AshAuthentication.Jwt.token_for_user(user)

    %{tenant: tenant, user: user, jwt: jwt}
  end

  defp request(credential) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{credential}")
    |> put_req_header("content-type", "application/vnd.api+json")
    |> get(@path)
  end

  defp cached?(credential) do
    :ets.whereis(@table) != :undefined and
      :ets.lookup(@table, CachedApiKeyAuth.cache_key(credential)) != []
  end

  # Revokes every stored token for the user without touching the user record,
  # which is what a password change does. Going through `:update_admin_status`
  # instead would also fire `InvalidateApiKeyCache` and so clear the poisoned
  # entry by hand, hiding the defect under test.
  defp revoke_tokens!(user) do
    strategy = AshAuthentication.Info.strategy!(User, :log_out_everywhere)
    :ok = AshAuthentication.Strategy.action(strategy, :log_out_everywhere, %{user: user}, [])
  end

  test "a JWT bearer token is not cached as an API key", ctx do
    assert request(ctx.jwt).status == 200

    refute cached?(ctx.jwt)
  end

  test "a revoked JWT is refused on the very next request", ctx do
    assert request(ctx.jwt).status == 200

    revoke_tokens!(ctx.user)

    assert request(ctx.jwt).status == 401
  end

  test "a real API key is still cached", ctx do
    api_key =
      TestHelpers.create_api_key(ctx.user, ctx.tenant).__metadata__[:plaintext_api_key]

    assert request(api_key).status == 200

    assert cached?(api_key)
  end

  # The table is public and named, and it held every key it had seen as
  # written: anything on the node could read the keys back out of it.
  test "the cache does not hold the key itself", ctx do
    api_key =
      TestHelpers.create_api_key(ctx.user, ctx.tenant).__metadata__[:plaintext_api_key]

    assert request(api_key).status == 200

    refute Enum.any?(:ets.tab2list(@table), fn entry -> api_key in Tuple.to_list(entry) end)
  end

  # A cached key went on authenticating for the rest of the cache's minute
  # after its own expiry.
  test "a key stops authenticating at its expiry, cached or not", ctx do
    api_key =
      TestHelpers.create_api_key(ctx.user, ctx.tenant, %{
        expires_at: DateTime.add(DateTime.utc_now(), 1, :second)
      }).__metadata__[:plaintext_api_key]

    assert request(api_key).status == 200
    assert cached?(api_key)

    Process.sleep(1_200)

    assert request(api_key).status == 401
  end
end
