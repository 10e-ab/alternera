defmodule AlterneraProxy.Integration.UpstreamMtlsPoolIsolationTest do
  @moduledoc """
  T006 — pool-key identity isolation
  (specs/028-upstream-mtls-client/contracts/identity_selection.md §4,
  FR-009/FR-010; research R8).

  The mechanism under test: `client_identity_fp` becomes the 6th element
  of the H1 pool key, so

    * connections dialed under different identities (or none) can never
      be interchanged — different fp ⇒ different pool, by construction;
    * rotating/deactivating a cert changes the fp ⇒ new key ⇒ fresh
      pools; the stranded old pool drains via the existing sweeper with
      NO invalidation plumbing.

  These tests pin the key semantics through the PUBLIC pool API
  (acquire idempotence, `list_pools/0`, `stop_tenant/1`) — no Registry
  tuple introspection, so the exact key layout stays an implementation
  detail.

  H2: the holder + `H2AcquireCoordinator` keys get the same 6th element
  in T015; their isolation is asserted in T015's tests (a holder
  `acquire/5` performs a full upstream H2 SETTINGS exchange, which the
  T001 fixture server deliberately does not speak).

  Written TDD-first: RED until T013/T014 (pool key + plumb).
  """
  use AlterneraProxy.DataCase, async: false

  @moduletag :integration

  alias AlterneraProxy.Proxy.Streaming.H1ConnectionPool
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  # Fingerprints for two DISTINCT identities (leaf material differs).
  defp fingerprints do
    fx = MtlsFixtures.fixtures()
    deep = MtlsFixtures.deep_client()

    [leaf_der | _] =
      deep.cert_pem
      |> :public_key.pem_decode()
      |> Enum.map(fn {:Certificate, der, :not_encrypted} -> der end)

    {fx.client.fingerprint_sha256, :crypto.hash(:sha256, leaf_der) |> Base.encode16(case: :lower)}
  end

  # The pool never needs a live upstream to be CREATED (dialing is lazy),
  # but give it a real listener so nothing errors on eager-dial designs.
  defp parked_upstream do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    on_exit(fn -> :gen_tcp.close(listener) end)
    port
  end

  setup do
    tenant = TestHelpers.create_tenant()
    on_exit(fn -> H1ConnectionPool.stop_tenant(tenant.id) end)
    {:ok, tenant: tenant}
  end

  test "same target, different identity fingerprints → different pools; same fp → same pool",
       %{tenant: tenant} do
    port = parked_upstream()
    {fp_a, fp_b} = fingerprints()

    {:ok, pool_a} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    {:ok, pool_a_again} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    {:ok, pool_b} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_b
      )

    assert pool_a == pool_a_again
    assert pool_a != pool_b
  end

  test "identity-less and identity-carrying acquires never share a pool (FR-010)",
       %{tenant: tenant} do
    port = parked_upstream()
    {fp_a, _} = fingerprints()

    {:ok, plain_pool} = H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http, size: 1)

    {:ok, identity_pool} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    assert plain_pool != identity_pool

    # nil fp is the SAME key as no fp — not a third pool.
    {:ok, nil_pool} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: nil
      )

    assert nil_pool == plain_pool
  end

  test "two tenants with the same fingerprint still get distinct pools", %{tenant: tenant} do
    port = parked_upstream()
    {fp_a, _} = fingerprints()
    other_tenant = TestHelpers.create_tenant()
    on_exit(fn -> H1ConnectionPool.stop_tenant(other_tenant.id) end)

    {:ok, pool_1} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    {:ok, pool_2} =
      H1ConnectionPool.acquire(other_tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    assert pool_1 != pool_2
  end

  test "rotation: new fingerprint spawns a fresh pool; the old pool is stranded, not reused",
       %{tenant: tenant} do
    port = parked_upstream()
    {fp_v1, fp_v2} = fingerprints()

    {:ok, old_pool} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_v1
      )

    # "Rotate": requests now select the v2 identity → acquire under fp_v2.
    {:ok, new_pool} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_v2
      )

    assert new_pool != old_pool
    # The stranded pool still exists (sweeper's job, not acquire's) …
    assert Process.alive?(old_pool)
    # … but no new acquire under the CURRENT identity ever returns it.
    {:ok, again} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_v2
      )

    assert again == new_pool
  end

  test "list_pools/0 exposes the identity fingerprint per pool", %{tenant: tenant} do
    port = parked_upstream()
    {fp_a, _} = fingerprints()

    {:ok, _} = H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http, size: 1)

    {:ok, _} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    pools =
      H1ConnectionPool.list_pools()
      |> Enum.filter(&(&1.tenant_id == tenant.id))

    assert length(pools) == 2

    fps = pools |> Enum.map(& &1.client_identity_fp) |> Enum.sort()
    assert fps == Enum.sort([nil, fp_a])
  end

  test "stop_tenant/1 terminates identity-carrying pools too", %{tenant: tenant} do
    port = parked_upstream()
    {fp_a, fp_b} = fingerprints()

    {:ok, p1} = H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http, size: 1)

    {:ok, p2} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_a
      )

    {:ok, p3} =
      H1ConnectionPool.acquire(tenant.id, "127.0.0.1", port, :http,
        size: 1,
        client_identity_fp: fp_b
      )

    assert H1ConnectionPool.stop_tenant(tenant.id) == 3

    for pid <- [p1, p2, p3] do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 2_000
    end
  end
end
