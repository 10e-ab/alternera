defmodule AlterneraProxy.SSL.ClientIdentityStoreTest do
  @moduledoc """
  T003 — selection + cache contract for
  `AlterneraProxy.SSL.ClientIdentityStore`
  (specs/028-upstream-mtls-client/contracts/identity_selection.md §1, §5).

  Pinned API:

    * `select(tenant_id | nil, hostname)` →
      `{:ok, identity} | :none | {:error, :poisoned}` — pure ETS read,
      no DB/Vault work at call time
    * `refresh_tenant(tenant_id)` → `:ok` — synchronous, performs the DB
      read + Vault decrypt IN THE CALLING PROCESS and writes the ETS
      entry directly. This is what makes the resource write-hook both
      sandbox-visible in tests and post-commit-correct in production
      (contrast: `SiteCache.refresh/0` reads from the GenServer process
      and is invisible under the test sandbox).

  The resource's write actions carry a refresh hook, so `select/2` must
  reflect Ash writes with NO manual refresh in these tests — except the
  poisoning test, which corrupts the row behind Ash's back and refreshes
  explicitly.

  Written TDD-first: fails with UndefinedFunctionError until T011.
  """
  # async: false — two tests assert on captured logs, and the test env runs
  # `config :logger, level: :none`, so setup raises the global Logger level
  # (the established pattern, see data_masker_invalid_pattern_test.exs).
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.SSL.ClientIdentityStore
  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup do
    # Module-scoped: the primary level is global, so raising it here would
    # unmute every other test and background worker for the duration.
    Logger.put_module_level(AlterneraProxy.SSL.ClientIdentityStore, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxy.SSL.ClientIdentityStore) end)

    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    {:ok, fx: fx, tenant: tenant, admin: admin}
  end

  defp create_cert!(ctx, overrides) do
    params =
      Map.merge(
        %{
          name: "cert-#{System.unique_integer([:positive])}",
          cert_pem: ctx.fx.client.cert_pem,
          chain_pem: ctx.fx.client.chain_pem,
          key_pem: ctx.fx.client.key_pem_plain,
          host_patterns: ["upstream.example.com"]
        },
        overrides
      )

    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, params,
      actor: ctx.admin,
      tenant: ctx.tenant.id,
      authorize?: true
    )
    |> Ash.create!()
  end

  defp deactivate!(cert, ctx) do
    cert
    |> Ash.Changeset.for_update(:deactivate, %{},
      actor: ctx.admin,
      tenant: ctx.tenant.id,
      authorize?: true
    )
    |> Ash.update!()
  end

  describe "select/2 matching" do
    test "exact pattern matches, non-matching host → :none", ctx do
      create_cert!(ctx, %{host_patterns: ["eu1.ingest.example.com"]})

      assert {:ok, identity} =
               ClientIdentityStore.select(ctx.tenant.id, "eu1.ingest.example.com")

      assert identity.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
      assert ClientIdentityStore.select(ctx.tenant.id, "other.example.com") == :none
    end

    # host-pattern-cases.md rows 7 and 8 (feature 044 widened the suffix
    # from one label to any depth, as for the skip list).
    test "suffix matches at any depth, never the apex", ctx do
      create_cert!(ctx, %{host_patterns: ["*.ingest.example.com"]})

      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "eu1.ingest.example.com")
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "a.b.ingest.example.com")
      assert ClientIdentityStore.select(ctx.tenant.id, "ingest.example.com") == :none
      assert ClientIdentityStore.select(ctx.tenant.id, "foringest.example.com") == :none
    end

    # Rows 2, 3 and 10.
    test "matching is case-insensitive and ignores a trailing dot", ctx do
      create_cert!(ctx, %{host_patterns: ["Exact.Example.com", "*.ingest.example.com"]})

      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "EXACT.example.COM")
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "exact.example.com.")
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "EU1.INGEST.EXAMPLE.COM")
    end

    test "returned identity is handshake-ready", ctx do
      create_cert!(ctx, %{host_patterns: ["upstream.example.com"]})

      assert {:ok, identity} = ClientIdentityStore.select(ctx.tenant.id, "upstream.example.com")

      # certs_keys shape: leaf first, then intermediates, all DER.
      assert identity.cert_ders == [ctx.fx.client.cert_der | ctx.fx.client.chain_ders]

      # Key as a {type, der} tuple :ssl's certs_keys accepts; DER must
      # round-trip through :public_key (i.e. it is REAL decrypted key
      # material, not a Vault blob).
      assert {key_type, key_der} = identity.key
      assert is_atom(key_type) and is_binary(key_der)
      assert _decoded = :public_key.der_decode(key_type, key_der)
    end

    test "nil tenant (no tenant context) → :none even with certs present", ctx do
      create_cert!(ctx, %{host_patterns: ["upstream.example.com"]})
      assert ClientIdentityStore.select(nil, "upstream.example.com") == :none
    end

    test "tenant isolation: another tenant's certs are invisible", ctx do
      create_cert!(ctx, %{host_patterns: ["upstream.example.com"]})
      other_tenant = TestHelpers.create_tenant()

      assert ClientIdentityStore.select(other_tenant.id, "upstream.example.com") == :none
    end
  end

  describe "select/2 precedence (FR-007)" do
    test "exact beats wildcard regardless of age", ctx do
      exact = create_cert!(ctx, %{host_patterns: ["eu1.ingest.example.com"]})
      # Wildcard created LATER — newest must not beat more-specific.
      deep = MtlsFixtures.deep_client()

      _wildcard =
        create_cert!(ctx, %{
          cert_pem: deep.cert_pem,
          chain_pem: deep.chain_pem_ordered,
          key_pem: deep.key_pem,
          host_patterns: ["*.ingest.example.com"]
        })

      assert {:ok, identity} =
               ClientIdentityStore.select(ctx.tenant.id, "eu1.ingest.example.com")

      assert identity.id == exact.id

      # A host only the wildcard covers still gets the wildcard.
      assert {:ok, other} = ClientIdentityStore.select(ctx.tenant.id, "us1.ingest.example.com")
      refute other.id == exact.id
    end

    test "a longer suffix beats a shorter one created later", ctx do
      ingest = create_cert!(ctx, %{host_patterns: ["*.ingest.example.com"]})
      Process.sleep(5)
      deep = MtlsFixtures.deep_client()

      example =
        create_cert!(ctx, %{
          cert_pem: deep.cert_pem,
          chain_pem: deep.chain_pem_ordered,
          key_pem: deep.key_pem,
          host_patterns: ["*.example.com"]
        })

      assert {:ok, identity} = ClientIdentityStore.select(ctx.tenant.id, "a.ingest.example.com")
      assert identity.id == ingest.id

      assert {:ok, identity} = ClientIdentityStore.select(ctx.tenant.id, "b.example.com")
      assert identity.id == example.id
    end

    test "a deep host: exact still beats a suffix created later", ctx do
      exact = create_cert!(ctx, %{host_patterns: ["a.eu1.ingest.example.com"]})
      deep = MtlsFixtures.deep_client()

      _wildcard =
        create_cert!(ctx, %{
          cert_pem: deep.cert_pem,
          chain_pem: deep.chain_pem_ordered,
          key_pem: deep.key_pem,
          host_patterns: ["*.ingest.example.com"]
        })

      assert {:ok, identity} =
               ClientIdentityStore.select(ctx.tenant.id, "a.eu1.ingest.example.com")

      assert identity.id == exact.id
    end

    test "same specificity: newest wins and a warning is logged", ctx do
      _older = create_cert!(ctx, %{host_patterns: ["dup.example.com"]})
      Process.sleep(5)

      deep = MtlsFixtures.deep_client()

      newer =
        create_cert!(ctx, %{
          cert_pem: deep.cert_pem,
          chain_pem: deep.chain_pem_ordered,
          key_pem: deep.key_pem,
          host_patterns: ["dup.example.com"]
        })

      log =
        capture_log(fn ->
          assert {:ok, identity} = ClientIdentityStore.select(ctx.tenant.id, "dup.example.com")
          assert identity.id == newer.id
        end)

      assert log =~ "dup.example.com"
    end

    test "selection is deterministic: repeated calls return the same identity", ctx do
      create_cert!(ctx, %{host_patterns: ["stable.example.com", "*.stable.example.com"]})

      results =
        for _ <- 1..20 do
          {:ok, identity} = ClientIdentityStore.select(ctx.tenant.id, "stable.example.com")
          identity.fingerprint_sha256
        end

      assert [_single] = Enum.uniq(results)
    end
  end

  describe "lifecycle → cache coherence (FR-009, write-hook refresh)" do
    test "deactivate hides the identity immediately; activate restores it", ctx do
      cert = create_cert!(ctx, %{host_patterns: ["toggle.example.com"]})
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "toggle.example.com")

      cert = deactivate!(cert, ctx)
      assert ClientIdentityStore.select(ctx.tenant.id, "toggle.example.com") == :none

      cert
      |> Ash.Changeset.for_update(:activate, %{},
        actor: ctx.admin,
        tenant: ctx.tenant.id,
        authorize?: true
      )
      |> Ash.update!()

      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "toggle.example.com")
    end

    test "destroy hides the identity immediately", ctx do
      cert = create_cert!(ctx, %{host_patterns: ["gone.example.com"]})
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "gone.example.com")

      cert
      |> Ash.Changeset.for_destroy(:destroy, %{},
        actor: ctx.admin,
        tenant: ctx.tenant.id,
        authorize?: true
      )
      |> Ash.destroy!()

      assert ClientIdentityStore.select(ctx.tenant.id, "gone.example.com") == :none
    end

    test "host_patterns update re-scopes the identity immediately", ctx do
      cert = create_cert!(ctx, %{host_patterns: ["before.example.com"]})

      cert
      |> Ash.Changeset.for_update(:update, %{host_patterns: ["after.example.com"]},
        actor: ctx.admin,
        tenant: ctx.tenant.id,
        authorize?: true
      )
      |> Ash.update!()

      assert ClientIdentityStore.select(ctx.tenant.id, "before.example.com") == :none
      assert {:ok, _} = ClientIdentityStore.select(ctx.tenant.id, "after.example.com")
    end
  end

  describe "fail-closed poisoning (FR-011)" do
    test "undecryptable stored key → {:error, :poisoned} + error log, never :none", ctx do
      cert = create_cert!(ctx, %{host_patterns: ["poisoned.example.com"]})

      # Corrupt the encrypted key BEHIND Ash's back, then reload the cache
      # the way the periodic/refresh path would.
      {1, _} =
        AlterneraProxy.Repo.update_all(
          from(c in "upstream_client_certificates",
            where: c.id == type(^cert.id, :binary_id),
            update: [set: [key_pem_encrypted: "corrupt-not-a-vault-blob"]]
          ),
          []
        )

      log =
        capture_log(fn ->
          assert :ok = ClientIdentityStore.refresh_tenant(ctx.tenant.id)
        end)

      # The failure is LOGGED (never silently swallowed) …
      assert log =~ cert.id
      # … and dials for the matching host must fail closed, not fall
      # through to identity-less (:none would mean "connect without cert").
      # `select/2` logs that decision too, so capture it rather than printing
      # an expected error into the suite output — and assert on it while here.
      select_log =
        capture_log(fn ->
          assert {:error, :poisoned} =
                   ClientIdentityStore.select(ctx.tenant.id, "poisoned.example.com")
        end)

      assert select_log =~ "failing closed"

      # Unrelated hosts are unaffected.
      assert ClientIdentityStore.select(ctx.tenant.id, "unrelated.example.com") == :none
    end
  end
end
