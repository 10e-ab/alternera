defmodule AlterneraProxy.Proxy.JwksCacheTest do
  @moduledoc """
  A key set fetch that crashes fails that issuer's callers only: the cache
  process and its table outlive it. Keys whose refetch fails stay in use
  only up to `client_jwks_max_stale_ms` after their last good fetch.

  async: false — the cache is one named process and table.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Proxy.JwksCache

  test "a fetch that raises is an error for its caller, and the cache lives on" do
    before = Process.whereis(JwksCache)

    # No tenant and a URL that is no binary: the HTTP client raises.
    issuer = %{id: Ecto.UUID.generate(), jwks_url: 42, tenant_id: nil}

    # The answer the `:DOWN` of a crashed fetch gives.
    capture_log(fn ->
      assert {:error, "the key set fetch failed"} = JwksCache.keys(issuer)
    end)

    assert Process.whereis(JwksCache) == before
    assert Process.alive?(before)
  end

  describe "keys whose refetch fails" do
    setup do
      on_exit(&JwksCache.clear/0)
      jwk = JOSE.JWK.generate_key({:ec, "P-256"}) |> JOSE.JWK.to_public()
      # Port 1 on loopback: the refetch fails at once.
      issuer = %{
        id: Ecto.UUID.generate(),
        jwks_url: "https://127.0.0.1:1/jwks.json",
        tenant_id: nil
      }

      {:ok, issuer: issuer, jwk: jwk}
    end

    defp put_entry(issuer, jwk, fetched_ago_ms, attempted_ago_ms) do
      now = System.monotonic_time(:millisecond)

      :ets.insert(
        :proxy_jwks_cache,
        {issuer.id,
         %{
           url: issuer.jwks_url,
           keys: [jwk],
           fetched_at: now - fetched_ago_ms,
           attempted_at: now - attempted_ago_ms,
           expires_at: now - 1
         }}
      )
    end

    test "stay in use while their last good fetch is recent", %{issuer: issuer, jwk: jwk} do
      put_entry(issuer, jwk, 20 * 60_000, 60_000)

      capture_log(fn -> assert {:ok, [^jwk]} = JwksCache.keys(issuer) end)
      # Just tried: served without a fetch.
      assert {:ok, [^jwk]} = JwksCache.keys(issuer)
    end

    test "are refused once their last good fetch is too old", %{issuer: issuer, jwk: jwk} do
      put_entry(issuer, jwk, 2 * 3_600_000, 60_000)
      capture_log(fn -> assert {:error, _detail} = JwksCache.keys(issuer) end)

      # Nor are they served between fetches.
      put_entry(issuer, jwk, 2 * 3_600_000, 0)
      assert {:error, _detail} = JwksCache.keys(issuer)
    end
  end
end
