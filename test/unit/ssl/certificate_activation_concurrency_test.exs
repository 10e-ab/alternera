defmodule AlterneraProxy.SSL.CertificateActivationConcurrencyTest do
  @moduledoc """
  Pins the exclusivity guarantee both `:activate` actions make under
  concurrency, which the sibling-deactivation query alone did not provide.

  `TenantCertificate.activate/2` and `EndpointCertificate.activate/2` each
  deactivate the scope's other active rows and then set their own row active,
  in one transaction. Under `READ COMMITTED` two such transactions can each
  read a snapshot taken before the other committed, so neither sees a sibling
  to deactivate: the tenant case is then refused by the partial unique index
  (`unique_active_per_tenant`), and the endpoint case — which has no unique
  index, being exclusive installation-wide with no scoping column — silently
  ends up with two active rows. `AlterneraProxy.SSL.CertificateActivationLock`
  closes both by serializing activations per scope.

  These tests need REAL concurrent connections, so they run OUTSIDE the SQL
  sandbox (`Ecto.Adapters.SQL.Sandbox.unboxed_run/2`): under the sandbox every
  process shares one connection and one transaction, in which advisory locks
  are re-entrant and nothing can block. Rows are therefore committed for real
  and torn down in `on_exit`, and the file is `async: false` — ExUnit never
  overlaps a sync module with async ones, so no other test observes the
  installation-wide endpoint rows this creates.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Repo
  alias AlterneraProxy.SSL.CertificateActivationLock
  alias AlterneraProxy.SSL.EndpointCertificate
  alias AlterneraProxy.SSL.TenantCertificate
  alias Ecto.Adapters.SQL.Sandbox

  # Long enough that a lock-less activation (which takes single-digit
  # milliseconds) would certainly have finished, short enough to keep the
  # suite quick.
  @blocked_ms 700

  defp system, do: AlterneraProxy.SystemActor.new()

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  setup do
    tenant_id = Ecto.UUID.generate()
    other_tenant_id = Ecto.UUID.generate()

    context =
      unboxed(fn ->
        insert_tenant!(tenant_id)
        insert_tenant!(other_tenant_id)

        %{
          tenant_id: tenant_id,
          other_tenant_id: other_tenant_id,
          cert_a: create_tenant_cert!(tenant_id, "CA A"),
          cert_b: create_tenant_cert!(tenant_id, "CA B"),
          other_cert: create_tenant_cert!(other_tenant_id, "CA other"),
          endpoint_a: create_endpoint_cert!("endpoint A"),
          endpoint_b: create_endpoint_cert!("endpoint B")
        }
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!("DELETE FROM tenant_certificates WHERE tenant_id = ANY($1)", [
          [uuid(tenant_id), uuid(other_tenant_id)]
        ])

        Repo.query!("DELETE FROM tenants WHERE id = ANY($1)", [
          [uuid(tenant_id), uuid(other_tenant_id)]
        ])

        Repo.query!("DELETE FROM endpoint_certificates WHERE id = ANY($1)", [
          [uuid(context.endpoint_a.id), uuid(context.endpoint_b.id)]
        ])
      end)
    end)

    context
  end

  # A raw insert rather than `Ash.create`: a real tenant create also builds
  # per-tenant partitions and provisions a CA (both no-ops under the sandbox,
  # neither of which is a no-op out here), and none of that is needed to hang
  # certificate rows off a tenant id.
  defp insert_tenant!(tenant_id) do
    n = System.unique_integer([:positive])

    Repo.query!(
      """
      INSERT INTO tenants (id, name, slug, compiled_versions_to_keep, inserted_at, updated_at)
      VALUES ($1, $2, $3, 5, now(), now())
      """,
      [uuid(tenant_id), "Activation race #{n}", "activation-race-#{n}"]
    )
  end

  defp create_tenant_cert!(tenant_id, name) do
    {:ok, cert} =
      TenantCertificate.create(
        %{tenant_id: tenant_id, name: name, cert_type: :generated},
        actor: system(),
        tenant: tenant_id
      )

    cert
  end

  # Bare rows: `EndpointCertificate.activate/2` writes nothing to disk (the
  # provisioner owns materialization), so placeholder PEM is enough here.
  defp create_endpoint_cert!(subject) do
    {:ok, cert} =
      EndpointCertificate.create(
        %{
          cert_pem: "-- placeholder #{subject} --",
          key_pem_encrypted: "placeholder key",
          subject: subject,
          fingerprint_sha256: Base.encode16(:crypto.strong_rand_bytes(32)),
          hostnames: ["localhost"],
          valid_from: DateTime.utc_now() |> DateTime.truncate(:second),
          valid_until: DateTime.utc_now() |> DateTime.add(30, :day) |> DateTime.truncate(:second)
        },
        actor: system()
      )

    cert
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)

  # Holds `key` in an open transaction on a connection of its own until told to
  # release. Returns the holder pid; the lock is granted when this returns.
  defp hold_lock(key) do
    test = self()

    holder =
      spawn_link(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {class, object} = key
            Repo.query!("SELECT pg_advisory_xact_lock($1, $2)", [class, object])
            send(test, {:held, self()})

            receive do
              :release -> :ok
            after
              30_000 -> :timeout
            end
          end)
        end)
      end)

    assert_receive {:held, _}, 5_000
    holder
  end

  defp release(holder) do
    send(holder, :release)
  end

  defp activate_async(cert, opts) do
    Task.async(fn ->
      unboxed(fn ->
        case cert do
          %TenantCertificate{} -> TenantCertificate.activate(cert, opts)
          %EndpointCertificate{} -> EndpointCertificate.activate(cert, opts)
        end
      end)
    end)
  end

  defp active_ids(:tenant, tenant_id) do
    %{rows: rows} =
      unboxed(fn ->
        Repo.query!(
          "SELECT id FROM tenant_certificates WHERE tenant_id = $1 AND active ORDER BY id",
          [uuid(tenant_id)]
        )
      end)

    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp active_ids(:endpoint, ids) do
    %{rows: rows} =
      unboxed(fn ->
        Repo.query!(
          "SELECT id FROM endpoint_certificates WHERE id = ANY($1) AND active ORDER BY id",
          [Enum.map(ids, &uuid/1)]
        )
      end)

    Enum.map(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp advisory_lock_held?({class, object}) do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!(
          """
          SELECT count(*) FROM pg_locks
          WHERE locktype = 'advisory' AND classid = $1::int::oid AND objid = $2::int::oid
            AND granted
          """,
          [class, object]
        )
      end)

    count > 0
  end

  describe "tenant certificate activation" do
    test "waits for another transaction holding that tenant's activation lock", %{
      tenant_id: tenant_id,
      cert_a: cert_a,
      cert_b: cert_b
    } do
      {:ok, _} =
        unboxed(fn -> TenantCertificate.activate(cert_a, actor: system(), tenant: tenant_id) end)

      holder = hold_lock(CertificateActivationLock.tenant_lock_key(tenant_id))
      task = activate_async(cert_b, actor: system(), tenant: tenant_id)

      refute Task.yield(task, @blocked_ms),
             "activation did not wait for the tenant's activation lock"

      release(holder)

      assert {:ok, {:ok, activated}} = Task.yield(task, 10_000)
      assert activated.active
      assert active_ids(:tenant, tenant_id) == [cert_b.id]
    end

    test "is not blocked by another tenant's activation lock", %{
      tenant_id: tenant_id,
      other_tenant_id: other_tenant_id,
      cert_b: cert_b
    } do
      holder = hold_lock(CertificateActivationLock.tenant_lock_key(other_tenant_id))

      task = activate_async(cert_b, actor: system(), tenant: tenant_id)

      # The same 10 s as every other completion wait here: 5 s ran out on a
      # loaded CI runner. A real contention would still fail it, because the
      # lock is only released after this wait.
      assert {:ok, {:ok, _}} = Task.yield(task, 10_000),
             "activation contended with an unrelated tenant's lock"

      release(holder)
    end

    test "holds the lock for the whole transaction, not just the sibling read", %{
      tenant_id: tenant_id,
      cert_a: cert_a,
      cert_b: cert_b
    } do
      {:ok, _} =
        unboxed(fn -> TenantCertificate.activate(cert_a, actor: system(), tenant: tenant_id) end)

      # Pin the sibling row so the activation stalls mid-transaction, after it
      # has taken the advisory lock and while it is deactivating cert_a.
      test = self()

      pinner =
        spawn_link(fn ->
          unboxed(fn ->
            Repo.transaction(fn ->
              Repo.query!("SELECT id FROM tenant_certificates WHERE id = $1 FOR UPDATE", [
                uuid(cert_a.id)
              ])

              send(test, {:pinned, self()})

              receive do
                :release -> :ok
              after
                30_000 -> :timeout
              end
            end)
          end)
        end)

      assert_receive {:pinned, _}, 5_000

      task = activate_async(cert_b, actor: system(), tenant: tenant_id)
      key = CertificateActivationLock.tenant_lock_key(tenant_id)

      assert eventually(fn -> advisory_lock_held?(key) end),
             "the activation released its lock before finishing its transaction"

      refute Task.yield(task, 100)

      send(pinner, :release)

      assert {:ok, {:ok, _}} = Task.yield(task, 10_000)
      assert active_ids(:tenant, tenant_id) == [cert_b.id]
      refute advisory_lock_held?(key)
    end

    test "two concurrent activations both succeed and leave exactly one active", %{
      tenant_id: tenant_id,
      cert_a: cert_a,
      cert_b: cert_b
    } do
      opts = [actor: system(), tenant: tenant_id]

      results =
        [cert_a, cert_b]
        |> Enum.map(&activate_async(&1, opts))
        |> Enum.map(&Task.await(&1, 15_000))

      assert Enum.all?(results, &match?({:ok, _}, &1)),
             "an activation was refused: #{inspect(results)}"

      assert length(active_ids(:tenant, tenant_id)) == 1
    end
  end

  describe "endpoint certificate activation" do
    test "waits for another transaction holding the installation-wide lock", %{
      endpoint_a: endpoint_a,
      endpoint_b: endpoint_b
    } do
      {:ok, _} = unboxed(fn -> EndpointCertificate.activate(endpoint_a, actor: system()) end)

      holder = hold_lock(CertificateActivationLock.endpoint_lock_key())
      task = activate_async(endpoint_b, actor: system())

      refute Task.yield(task, @blocked_ms),
             "activation did not wait for the endpoint activation lock"

      release(holder)

      assert {:ok, {:ok, _}} = Task.yield(task, 10_000)
      assert active_ids(:endpoint, [endpoint_a.id, endpoint_b.id]) == [endpoint_b.id]
    end

    test "two concurrent activations leave exactly one active row", %{
      endpoint_a: endpoint_a,
      endpoint_b: endpoint_b
    } do
      results =
        [endpoint_a, endpoint_b]
        |> Enum.map(&activate_async(&1, actor: system()))
        |> Enum.map(&Task.await(&1, 15_000))

      assert Enum.all?(results, &match?({:ok, _}, &1)),
             "an activation was refused: #{inspect(results)}"

      # No unique index backs this table, so without the lock both rows can end
      # up active and the listener picks between them arbitrarily.
      assert length(active_ids(:endpoint, [endpoint_a.id, endpoint_b.id])) == 1
    end
  end

  defp eventually(fun, attempts \\ 50) do
    Enum.reduce_while(1..attempts, false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(20)
        {:cont, false}
      end
    end)
  end
end
