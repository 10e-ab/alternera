defmodule AlterneraProxy.Testing.AuthTokenCacheTest do
  @moduledoc """
  Contract tests for `AuthTokenCache` (025 FR-010/011/013/015).

  The proxy dial is substituted by `AlterneraProxy.Test.StubInternalHttpClient`
  and an Agent counts endpoint hits (to prove single-flight and cache reuse).
  Refreshes run in a task under the cache GenServer, which the stub reaches
  because its handler lives in a named Agent rather than the process
  dictionary — no per-process allowance needed.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Test.StubInternalHttpClient, as: Stub
  alias AlterneraProxy.Testing.AuthHostMatcher
  alias AlterneraProxy.Testing.AuthProfile
  alias AlterneraProxy.Testing.AuthTokenCache

  setup do
    Stub.install()

    tenant = AlterneraProxy.TestHelpers.create_tenant()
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

  # Install a handler that counts endpoint hits before delegating.
  defp install_stub(hits, fun) do
    Stub.stub(fn req ->
      Agent.update(hits, &(&1 + 1))
      fun.(req)
    end)
  end

  defp ok_response(expires_in) do
    fn _req -> Stub.json(%{"access_token" => "tok", "expires_in" => expires_in}) end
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
    install_stub(hits, fn _req ->
      # Hold the refresh so concurrent callers queue behind it.
      Process.sleep(50)
      Stub.json(%{"access_token" => "tok", "expires_in" => 3600})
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

  # Spec 054 FR-013: the fetch is recorded in the trace of the caller that
  # started it; a caller that only waits on it does not change that.
  test "the fetch carries its starting caller's trace", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    test_pid = self()
    starter = Uniq.UUID.uuid7()
    waiter = Uniq.UUID.uuid7()

    install_stub(hits, fn req ->
      send(test_pid, {:fetching, Keyword.get(req.opts, :trace_id), self()})

      receive do
        :go -> :ok
      after
        2_000 -> :ok
      end

      Stub.json(%{"access_token" => "tok", "expires_in" => 3600})
    end)

    first =
      Task.async(fn ->
        AuthTokenCache.ensure_token(tenant_id, profile, nil, trace_id: starter)
      end)

    assert_receive {:fetching, ^starter, fetch_task}, 2_000

    second =
      Task.async(fn -> AuthTokenCache.ensure_token(tenant_id, profile, nil, trace_id: waiter) end)

    # The second caller is parked on the in-flight fetch before it ends.
    Process.sleep(50)
    send(fetch_task, :go)

    assert {:ok, %{token: "tok"}} = Task.await(first)
    assert {:ok, %{token: "tok"}} = Task.await(second)
    assert Agent.get(hits, & &1) == 1
    refute_received {:fetching, _, _}
  end

  test "a fetch without a trace sends none", %{tenant_id: tenant_id, profile: profile, hits: hits} do
    test_pid = self()

    install_stub(hits, fn req ->
      send(test_pid, {:fetching, Keyword.get(req.opts, :trace_id)})
      Stub.json(%{"access_token" => "tok", "expires_in" => 3600})
    end)

    assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
    assert_receive {:fetching, nil}
  end

  test "failures are not cached as tokens but recorded in last_result", %{
    tenant_id: tenant_id,
    profile: profile,
    hits: hits
  } do
    install_stub(hits, fn _req -> Stub.text(500, "boom") end)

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

  describe "a change on another node" do
    defp from_another_node(message) do
      Phoenix.PubSub.broadcast(AlterneraProxy.PubSub, "auth_profiles:changes", message)
      :sys.get_state(AuthTokenCache)
    end

    defp matcher_cached?(tenant_id) do
      :ets.lookup(:auth_host_matcher_cache, tenant_id) != []
    end

    test "a changed profile loses its tokens and its tenant's list", %{
      tenant_id: tenant_id,
      profile: profile,
      hits: hits
    } do
      install_stub(hits, ok_response(3600))
      assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
      AuthHostMatcher.match_url(tenant_id, "https://idp.example.com/")
      assert matcher_cached?(tenant_id)

      from_another_node({:auth_profile_changed, tenant_id, profile.id})

      assert AuthTokenCache.status(tenant_id, profile.id, nil).state == :none
      refute matcher_cached?(tenant_id)
    end

    test "a rotated profile loses its list and keeps its tokens", %{
      tenant_id: tenant_id,
      profile: profile,
      hits: hits
    } do
      install_stub(hits, ok_response(3600))
      assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
      AuthHostMatcher.match_url(tenant_id, "https://idp.example.com/")

      from_another_node({:auth_profile_rotated, tenant_id})

      assert AuthTokenCache.status(tenant_id, profile.id, nil).state == :valid
      refute matcher_cached?(tenant_id)
    end

    test "the sweep drops lists and tokens with no expiry, not expiring ones", %{
      tenant_id: tenant_id,
      profile: profile,
      hits: hits
    } do
      install_stub(hits, ok_response(3600))
      assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
      AuthHostMatcher.match_url(tenant_id, "https://idp.example.com/")

      static =
        AuthProfile
        |> Ash.Changeset.for_create(
          :create,
          %{
            name: "S-#{System.unique_integer([:positive])}",
            host_pattern: "static.example.com",
            grant_type: :static_token,
            static_token: "forever"
          },
          tenant: tenant_id
        )
        |> Ash.create!(tenant: tenant_id, authorize?: false)

      assert {:ok, _} = AuthTokenCache.ensure_token(tenant_id, static, nil)

      send(AuthTokenCache, :sweep)
      :sys.get_state(AuthTokenCache)

      assert AuthTokenCache.status(tenant_id, static.id, nil).state == :none
      assert AuthTokenCache.status(tenant_id, profile.id, nil).state == :valid
      refute matcher_cached?(tenant_id)
    end

    test "the sweep keeps a failed fetch's cooldown", %{
      tenant_id: tenant_id,
      profile: profile,
      hits: hits
    } do
      install_stub(hits, fn _req -> Stub.text(500, "boom") end)
      assert {:error, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)

      send(AuthTokenCache, :sweep)
      :sys.get_state(AuthTokenCache)

      assert {:error, _} = AuthTokenCache.ensure_token(tenant_id, profile, nil)
      assert Agent.get(hits, & &1) == 1
    end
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
