defmodule ReactiveProxyWeb.RevokeTokensWebPathTest do
  @moduledoc """
  End-to-end proof that `ReactiveProxy.Accounts.Changes.RevokeTokensOnPasswordChange`
  actually protects the two real request paths, not just the JWT itself:

    * A browser session — `AshAuthentication.Plug.Helpers.retrieve_from_session/3`
      reads the FULL token out of the session (this resource has
      `require_token_presence_for_authentication? true`, so `store_in_session/2`
      puts the token itself in the cookie, not just a subject), then both
      `AshAuthentication.Jwt.verify/2` AND an explicit `jti` presence check
      against the token resource must pass.
    * A bearer token against a JSON:API route — `:load_from_bearer` calls
      `AshAuthentication.Jwt.verify/2` directly.

  Also confirms (documents, not merely asserts) that API keys are a SEPARATE
  credential the `api_key` strategy owns, unaffected by a password change —
  intentionally not revoked here.

  ## A SEPARATE bug this test file surfaced, not fixed here

  `ReactiveProxyWeb.Plugs.CachedApiKeyAuth` sits in the `:api` pipeline right
  after `:load_from_bearer` + `:set_actor, :user`, to cache API-key lookups.
  `AshAuthentication.Strategy.ApiKey.Plug`'s default `header_prefix` is also
  `"Bearer "` — the SAME prefix a JWT bearer token uses — so
  `CachedApiKeyAuth` extracts and tries to treat every JWT as an api-key
  candidate too. On a cache miss it calls the real `ApiKeyPlug`, then does:

      if not conn.halted and Map.has_key?(conn.assigns, inner_opts.assign) do
        cache_put(api_key, conn.assigns[inner_opts.assign])
      end

  `Map.has_key?/2` is true simply because `:load_from_bearer` already put
  `:current_user` there moments earlier for a VALID JWT — regardless of
  whether the api-key plug itself found anything. So a successful JWT bearer
  request caches "this exact JWT string → this user" as if it were a real
  API key, for `api_key_cache_ttl_ms` (60s by default,
  `ReactiveProxy.Settings.Defaults.api_key_cache_ttl_ms/0`). Replaying the
  SAME JWT string afterward — even a REVOKED, DISABLED-user, or expired
  one — hits that stale cache and re-authenticates via
  `Ash.PlugHelpers.set_actor/2` WITHOUT ever calling `Jwt.verify/2` again,
  for up to that TTL. Confirmed directly: the "before" request in the bearer
  test below populates the cache as a side effect merely by succeeding: a
  revoked token's `Jwt.verify/2` correctly returns `:error`
  (`refute alive?(token)` — proven repeatedly in
  `revoke_tokens_on_password_change_test.exs`), yet the SAME token kept
  authenticating over `/api/json/users/search` afterward until the cache TTL
  passed.

  This is a genuine, pre-existing, and broader gap than password-change
  revocation — it equally blunts session/token invalidation on account
  disable and ordinary JWT expiry, on any route behind `:api`. It is out of
  scope for this change (fixing it means `CachedApiKeyAuth` must not treat
  "the assign was already present" as "I authenticated this"). Flagged
  separately. The bearer test below sets
  `api_key_cache_ttl_ms` to 0 for its own duration (`async: false`, and the
  cache table is cleared before/after) specifically to route around this
  and test what THIS change is actually responsible for — `:load_from_bearer`
  itself correctly rejecting a revoked token — not to hide the finding.
  """
  use ReactiveProxyWeb.ConnCase, async: false

  import ReactiveProxy.TestHelpers

  alias AshAuthentication.Plug.Helpers, as: AuthPlugHelpers
  alias ReactiveProxy.Accounts.{ApiKey, Tenant, User}
  alias ReactiveProxyWeb.Plugs.CachedApiKeyAuth

  @password "password123"
  @cache_table :mcp_api_key_cache

  defp real_sign_in(conn, user, password \\ @password) do
    {:ok, signed_in} =
      User
      |> Ash.Query.for_read(
        :sign_in_with_password,
        %{email: to_string(user.email), password: password},
        context: %{private: %{ash_authentication?: true}}
      )
      |> Ash.read_one(authorize?: false)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AuthPlugHelpers.store_in_session(signed_in)

    {conn, signed_in}
  end

  describe "browser session" do
    test "a request with the OLD session cookie is treated as signed out after :change_password" do
      user = create_user(%{password: @password})
      {conn, _signed_in} = real_sign_in(build_conn(), user)

      # Sanity: the session works before the change — a dead render of an
      # authenticated page does not redirect to sign-in.
      before_resp = get(conn, "/monitor")
      refute before_resp.status == 302 and redirected_to(before_resp) == "/sign-in"

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   current_password: @password,
                   password: "brand-new-password-1",
                   password_confirmation: "brand-new-password-1"
                 },
                 action: :change_password,
                 actor: user
               )

      # Re-using the SAME conn replays the same session cookie — the old
      # token it carries must no longer authenticate. The session pipeline
      # does not go through CachedApiKeyAuth (that only reads the
      # Authorization header), so it is not subject to the caching gap
      # this file's moduledoc describes.
      after_resp = get(conn, "/monitor")
      assert after_resp.status == 302
      assert redirected_to(after_resp) == "/sign-in"
    end
  end

  describe "bearer token against a JSON:API route" do
    setup do
      # Route around the separate CachedApiKeyAuth gap described in this
      # file's moduledoc (a JWT bearer success gets cached as if it were an
      # API key, masking revocation for up to the cache TTL) — set the TTL
      # to 0 so every lookup is treated as expired, isolating what THIS
      # change is responsible for: `:load_from_bearer` itself rejecting a
      # revoked token.
      previous = :persistent_term.get({CachedApiKeyAuth, :ttl_ms}, :not_set)
      :persistent_term.put({CachedApiKeyAuth, :ttl_ms}, 0)
      if :ets.whereis(@cache_table) != :undefined, do: :ets.delete_all_objects(@cache_table)

      on_exit(fn ->
        case previous do
          :not_set -> :persistent_term.erase({CachedApiKeyAuth, :ttl_ms})
          value -> :persistent_term.put({CachedApiKeyAuth, :ttl_ms}, value)
        end

        if :ets.whereis(@cache_table) != :undefined, do: :ets.delete_all_objects(@cache_table)
      end)

      :ok
    end

    test "a request with the OLD bearer token gets 401 after :change_password" do
      user = create_user(%{password: @password})
      {_conn, signed_in} = real_sign_in(build_conn(), user)
      token = signed_in.__metadata__.token

      before_resp =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/json/users/search")

      refute before_resp.status == 401

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   current_password: @password,
                   password: "brand-new-password-2",
                   password_confirmation: "brand-new-password-2"
                 },
                 action: :change_password,
                 actor: user
               )

      after_resp =
        build_conn()
        |> put_req_header("authorization", "Bearer #{token}")
        |> get("/api/json/users/search")

      assert after_resp.status == 401
    end
  end

  describe "API keys are a separate credential, intentionally not revoked by a password change" do
    test "an API key issued before a password change still authenticates afterward" do
      user = create_user(%{password: @password})

      tenant =
        Tenant
        |> Ash.Changeset.for_create(:create, %{
          name: "Revocation Web Path #{System.unique_integer()}"
        })
        |> Ash.create!(authorize?: false)

      api_key =
        ApiKey
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          user_id: user.id,
          name: "Key #{System.unique_integer()}",
          role: :log_viewer,
          expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
        })
        |> Ash.create!(authorize?: false)

      plaintext_key = api_key.__metadata__.plaintext_api_key

      assert {:ok, _} =
               Ash.update(
                 user,
                 %{
                   current_password: @password,
                   password: "brand-new-password-3",
                   password_confirmation: "brand-new-password-3"
                 },
                 action: :change_password,
                 actor: user
               )

      # sign_in_with_api_key is the read action the api_key strategy checks
      # presence/validity through — it is untouched by RevokeTokensOnPasswordChange,
      # which only ever calls the `log_out_everywhere` strategy (JWTs), not
      # anything api_key-related.
      assert {:ok, [%User{}]} =
               User
               |> Ash.Query.for_read(:sign_in_with_api_key, %{api_key: plaintext_key},
                 context: %{private: %{ash_authentication?: true}}
               )
               |> Ash.read(authorize?: false)
    end
  end
end
