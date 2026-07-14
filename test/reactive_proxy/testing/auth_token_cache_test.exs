defmodule ReactiveProxy.Testing.AuthTokenCacheTest do
  @moduledoc """
  Contract tests for `AuthTokenCache` (025 FR-010/011/013/015).

  The token endpoint is stubbed via `Req.Test`. Refreshes run inside the cache
  GenServer, so the stub is `allow/3`-ed to that process and an Agent counts
  actual endpoint hits (to prove single-flight and cache reuse).
  """
  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Testing.AuthProfile
  alias ReactiveProxy.Testing.AuthTokenCache

  @cache ReactiveProxy.Testing.AuthTokenCache

  setup do
    Application.put_env(:reactive_proxy, :auth_token_fetcher_req_options,
      plug: {Req.Test, AuthTokenCacheTest}
    )

    on_exit(fn -> Application.delete_env(:reactive_proxy, :auth_token_fetcher_req_options) end)

    tenant = ReactiveProxy.TestHelpers.create_tenant()
    {:ok, hits} = Agent.start_link(fn -> 0 end)

    profile =
      AuthProfile
      |> Ash.Changeset.for_create(
        :create,
        %{
          name: "P-#{System.unique_integer([:positive])}",
          host_pattern: "idp.example.com",
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret"
        },
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id, authorize?: false)

    on_exit(fn -> AuthTokenCache.invalidate_profile(profile.id) end)

    {:ok, tenant_id: tenant.id, profile: profile, hits: hits}
  end

  # Install a stub that counts endpoint hits, and grant the cache GenServer
  # access to it (refreshes run in that process, not the test process).
  defp install_stub(hits, fun) do
    Req.Test.stub(AuthTokenCacheTest, fn conn ->
      Agent.update(hits, &(&1 + 1))
      fun.(conn)
    end)

    Req.Test.allow(AuthTokenCacheTest, self(), Process.whereis(@cache))
  end

  defp ok_response(expires_in) do
    fn conn -> Req.Test.json(conn, %{"access_token" => "tok", "expires_in" => expires_in}) end
  end

  test "cache hit returns without a second fetch", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, ok_response(3600))

    assert {:ok, %{token: "tok"}} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
    assert {:ok, %{token: "tok"}} = AuthTokenCache.ensure_token(tenant_id, profile, nil)

    assert Agent.get(hits, & &1) == 1
  end

  test "a token within the 30s skew is refreshed", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    # expires_in 10s is inside the 30s refresh skew → always stale → refetch.
    install_stub(hits, ok_response(10))

    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)

    assert Agent.get(hits, & &1) == 2
  end

  test "single-flight: N concurrent callers on a stale key produce exactly one fetch", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, fn conn ->
      # Hold the refresh so concurrent callers queue behind it.
      Process.sleep(50)
      Req.Test.json(conn, %{"access_token" => "tok", "expires_in" => 3600})
    end)

    results =
      1..10
      |> Enum.map(fn _ ->
        Task.async(fn -> AuthTokenCache.ensure_token(tenant_id, profile, nil) end)
      end)
      |> Task.await_many(5_000)

    assert Enum.all?(results, &match?({:ok, %{token: "tok"}}, &1))
    assert Agent.get(hits, & &1) == 1
  end

  test "failures are not cached as tokens but recorded in last_result", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, fn conn -> Plug.Conn.send_resp(conn, 500, "boom") end)

    assert {:error, %{type: :auth_token_fetch_failed}} =
             AuthTokenCache.ensure_token(tenant_id, profile, nil)

    status = AuthTokenCache.status(tenant_id, profile.id, nil)
    assert status.state == :none
    assert {:error, _detail} = status.last_result
  end

  test "status/3 never triggers a fetch", %{tenant_id: tenant_id, profile: profile, hits: hits} do
    install_stub(hits, ok_response(3600))

    assert %{state: :none, last_result: nil} = AuthTokenCache.status(tenant_id, profile.id, nil)
    assert Agent.get(hits, & &1) == 0
  end

  test "fetch_now/3 forces a refresh even when cached", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, ok_response(3600))

    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
    assert {:ok, _} = AuthTokenCache.fetch_now(tenant_id, profile, nil)

    assert Agent.get(hits, & &1) == 2
  end

  test "fetch_now/3 is rate-limited: a rapid second force returns the cached outcome", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, ok_response(3600))

    # First force hits the endpoint; the immediate repeat is coalesced onto that
    # result within the cooldown window (protects the IdP from hammering).
    assert {:ok, %{token: token}} = AuthTokenCache.fetch_now(tenant_id, profile, nil)
    assert {:ok, %{token: ^token}} = AuthTokenCache.fetch_now(tenant_id, profile, nil)

    assert Agent.get(hits, & &1) == 1
  end

  test "invalidate_profile/1 clears cached tokens", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, ok_response(3600))

    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
    assert AuthTokenCache.status(tenant_id, profile.id, nil).state == :valid

    :ok = AuthTokenCache.invalidate_profile(profile.id)

    assert AuthTokenCache.status(tenant_id, profile.id, nil).state == :none
  end

  test "cache key includes environment_id (two environments → two tokens)", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, ok_response(3600))

    env_a = Ecto.UUID.generate()
    env_b = Ecto.UUID.generate()

    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, env_a)
    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, env_b)
    # each environment fetched once; re-request under env_a reuses its cache
    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, env_a)

    assert Agent.get(hits, & &1) == 2
    assert AuthTokenCache.status(tenant_id, profile.id, env_a).state == :valid
    assert AuthTokenCache.status(tenant_id, profile.id, env_b).state == :valid
  end
end
