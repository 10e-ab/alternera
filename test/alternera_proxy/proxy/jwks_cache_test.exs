defmodule AlterneraProxy.Proxy.JwksCacheTest do
  @moduledoc """
  A key set fetch that crashes fails that issuer's callers only: the cache
  process and its table outlive it.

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
end
