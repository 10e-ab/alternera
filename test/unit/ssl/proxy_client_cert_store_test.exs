defmodule AlterneraProxy.SSL.ProxyClientCertStoreTest do
  @moduledoc """
  T006 — store contract for `AlterneraProxy.SSL.ProxyClientCertStore`
  (specs/029-secure-forward-proxy/data-model.md §4, research.md R4).

  Pinned API:

    * `match(peer_der)` → `{:ok, entry}` or `{:error, :unknown | :inactive |
      :expired | :not_yet_valid | :user_inactive}` — computes the SHA-256
      fingerprint of the peer DER, single ETS lookup, and evaluates the
      active flags + validity window AT MATCH TIME (clock check at lookup, so
      expiry needs no reload).
    * `refresh()` → `:ok` — full reload from the DB executed IN THE CALLING
      PROCESS (what makes the resource write hooks sandbox-visible here and
      post-commit-correct in production, exactly like
      `ClientIdentityStore.refresh_tenant/1` and deliberately unlike
      `SiteCache.refresh/0`).
    * write-hook refresh on all five `SSL.ProxyClientCertificate` actions AND
      on `Accounts.ProxyUser` deactivate/destroy (entries denormalize
      `proxy_user_active`), so `match/1` must reflect Ash writes with NO
      manual refresh in these tests.
    * `handle_continue(:initial_load)` populates the table at boot, gated
      exactly like the periodic timer on `refresh_interval_ms == :disabled`
      (test env — no sandbox owner exists at app boot). The 028 boot-load
      incident (empty table for one full interval after every restart)
      applies verbatim; see client_identity_store_boot_test.exs.

  `async: false` + non-async DataCase (shared sandbox): the restarted
  store's own process must see this test's rows, and the named table is
  shared. ⚠️ Exactly ONE `GenServer.stop` of the supervised store in the
  whole file — repeated bounces trip the supervisor's restart intensity and
  tear the app down mid-suite (028 gotcha).

  Written TDD-first (RED): fails with UndefinedFunctionError /
  ArgumentError until the 029 store + resource land.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.ProxyClientCertStore
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  @store AlterneraProxy.SSL.ProxyClientCertStore
  @config_key AlterneraProxy.SSL.ProxyClientCertStore
  @table :proxy_client_cert_store

  # Data-model §4 entry shape — the full denormalized map, nothing extra
  # needed at handshake time, nothing sensitive carried along.
  @entry_keys Enum.sort([
                :proxy_user_id,
                :tenant_id,
                :display_name,
                :cert_active,
                :proxy_user_active,
                :auth_methods,
                :all_reverse_sites,
                :reverse_site_ids,
                :auth_match,
                # Per-user version pins ride in the entry so the accept path
                # stays ETS-only (no DB read in handler processes).
                :compiled_pipelines_version,
                :mock_version,
                :spy_version,
                :valid_from,
                :valid_until
              ])

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    # Unified auth model: only users with the :client_cert method selected
    # participate in handshake matching (evaluate/1 refuses otherwise).
    proxy_user =
      TestHelpers.create_proxy_user(tenant, %{
        auth_methods: [:password, :client_cert],
        auth_match: :any
      })

    # The ETS table is global and OUTLIVES the sandbox rollback — entries
    # loaded by one test (e.g. the boot-load test) would leak into the next
    # and shadow its :unknown baselines. Wipe between tests.
    if :ets.whereis(:proxy_client_cert_store) != :undefined do
      :ets.delete_all_objects(:proxy_client_cert_store)
    end

    prev = Application.get_env(:alternera_proxy, @config_key)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:alternera_proxy, @config_key)
        val -> Application.put_env(:alternera_proxy, @config_key, val)
      end
    end)

    {:ok, fx: fx, tenant: tenant, proxy_user: proxy_user}
  end

  defp register!(ctx, overrides \\ %{}) do
    params =
      Map.merge(
        %{
          name: "access-#{System.unique_integer([:positive])}",
          cert_pem: ctx.fx.client.cert_pem,
          proxy_user_id: ctx.proxy_user.id
        },
        overrides
      )

    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, params, tenant: ctx.tenant.id, authorize?: false)
    |> Ash.create!()
  end

  defp deactivate_cert!(cert, ctx) do
    cert
    |> Ash.Changeset.for_update(:deactivate, %{}, tenant: ctx.tenant.id, authorize?: false)
    |> Ash.update!()
  end

  # Simulate the post-boot state: table exists but is EMPTY (the create's
  # write hook has already populated it, which would mask a missing boot
  # load / refresh). async: false — nothing else races the shared table.
  defp wipe_table!, do: :ets.delete_all_objects(@table)

  # A hand-built entry planted behind the store's back — for the
  # validity-at-match-time cases, where a real registration is impossible
  # (the resource refuses expired/not-yet-valid PEMs at create).
  defp plant_entry!(fingerprint, ctx, overrides) do
    entry =
      Map.merge(
        %{
          proxy_user_id: ctx.proxy_user.id,
          tenant_id: ctx.tenant.id,
          display_name: ctx.proxy_user.display_name,
          cert_active: true,
          proxy_user_active: true,
          auth_methods: [:password, :client_cert],
          auth_match: :any,
          valid_from: DateTime.add(DateTime.utc_now(), -3600, :second),
          valid_until: DateTime.add(DateTime.utc_now(), 3600, :second)
        },
        overrides
      )

    true = :ets.insert(@table, {fingerprint, entry})
    entry
  end

  defp await_match(peer_der, waited_ms \\ 0) do
    case ProxyClientCertStore.match(peer_der) do
      {:ok, entry} ->
        {:ok, entry}

      {:error, _} = other when waited_ms >= 2_000 ->
        other

      {:error, _} ->
        Process.sleep(25)
        await_match(peer_der, waited_ms + 25)
    end
  end

  describe "match/1 outcome matrix" do
    test "registered active cert → {:ok, entry} with the full denormalized entry", ctx do
      register!(ctx)

      assert {:ok, entry} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      assert Enum.sort(Map.keys(entry)) == @entry_keys
      assert entry.proxy_user_id == ctx.proxy_user.id
      assert entry.tenant_id == ctx.tenant.id
      assert entry.display_name == ctx.proxy_user.display_name
      assert entry.cert_active == true
      assert entry.proxy_user_active == true
      assert entry.auth_methods == [:password, :client_cert]
      assert entry.auth_match == :any
      assert %DateTime{} = entry.valid_from
      assert %DateTime{} = entry.valid_until
    end

    test "a cert matching no registration → {:error, :unknown}", ctx do
      register!(ctx)
      stranger = MtlsFixtures.stranger_client()

      assert {:error, :unknown} = ProxyClientCertStore.match(stranger.cert_der)
    end

    test "user without the :client_cert method → {:error, :method_not_enabled}", ctx do
      register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # Dropping :client_cert from the user's methods excludes the
      # registration from handshake matching; the user's update hook
      # refreshes the store in-process (sandbox-visible).
      ctx.proxy_user
      |> Ash.Changeset.for_update(:update, %{auth_methods: [:password], auth_match: :any},
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.update!()

      assert {:error, :method_not_enabled} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "deactivated registration → {:error, :inactive}, never :unknown", ctx do
      cert = register!(ctx)
      deactivate_cert!(cert, ctx)

      # :inactive, not :unknown — the operator sees WHY the handshake was
      # refused (a registration exists but is switched off).
      assert {:error, :inactive} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "expired entry → {:error, :expired} at match time, without any reload", ctx do
      # Planted directly in ETS: validity is evaluated against the clock at
      # LOOKUP time, so a cert that expires while resident needs no refresh
      # to start being refused.
      stranger = MtlsFixtures.stranger_client()

      plant_entry!(stranger.fingerprint_sha256, ctx, %{
        valid_from: DateTime.add(DateTime.utc_now(), -7200, :second),
        valid_until: DateTime.add(DateTime.utc_now(), -3600, :second)
      })

      assert {:error, :expired} = ProxyClientCertStore.match(stranger.cert_der)
    end

    test "not-yet-valid entry → {:error, :not_yet_valid} at match time", ctx do
      stranger = MtlsFixtures.stranger_client()

      plant_entry!(stranger.fingerprint_sha256, ctx, %{
        valid_from: DateTime.add(DateTime.utc_now(), 3600, :second),
        valid_until: DateTime.add(DateTime.utc_now(), 7200, :second)
      })

      assert {:error, :not_yet_valid} = ProxyClientCertStore.match(stranger.cert_der)
    end

    test "deactivated proxy user → {:error, :user_inactive}", ctx do
      register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # The ProxyUser write hook must refresh the store — entries carry
      # proxy_user_active, so this cannot be evaluated lazily from the DB.
      {:ok, _} =
        ctx.proxy_user
        |> Ash.Changeset.for_update(:update, %{active: false})
        |> Ash.update(authorize?: false, tenant: ctx.tenant.id)

      assert {:error, :user_inactive} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end
  end

  describe "refresh/0 (caller-process reload)" do
    test "reloads the full table in the calling process — sandbox-visible", ctx do
      register!(ctx)
      wipe_table!()
      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # The DB row exists only inside this test's sandbox transaction; if
      # refresh/0 read from the GenServer process (the SiteCache shape) the
      # row would be invisible and this assertion would fail — which is the
      # exact contract being pinned.
      assert :ok = ProxyClientCertStore.refresh()

      assert {:ok, entry} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
      assert entry.proxy_user_id == ctx.proxy_user.id
    end
  end

  describe "write-hook refresh (no manual refresh anywhere below)" do
    test "create populates the store synchronously in the writing process", ctx do
      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      register!(ctx)

      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "deactivate hides, activate restores", ctx do
      cert = register!(ctx)

      cert = deactivate_cert!(cert, ctx)
      assert {:error, :inactive} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      cert
      |> Ash.Changeset.for_update(:activate, %{}, tenant: ctx.tenant.id, authorize?: false)
      |> Ash.update!()

      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "destroy removes the entry immediately", ctx do
      cert = register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      cert
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: ctx.tenant.id, authorize?: false)
      |> Ash.destroy!()

      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "disabling the tenant hides its certs; re-enabling restores them", ctx do
      register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # The tenant-disable write hook (RefreshAuthCachesOnDisabledChange)
      # refreshes the store, and the loader excludes disabled tenants — the
      # cert refuses like any unknown fingerprint.
      disabled = Ash.update!(ctx.tenant, %{disabled: true}, action: :update, authorize?: false)
      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      Ash.update!(disabled, %{disabled: false}, action: :update, authorize?: false)
      assert {:ok, entry} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
      assert entry.proxy_user_id == ctx.proxy_user.id
    end

    test "destroying the bound proxy user unbinds the cert and stops it matching", ctx do
      cert = register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      :ok = Ash.destroy(ctx.proxy_user, authorize?: false, tenant: ctx.tenant.id)

      # The registration SURVIVES the user's deletion (on_delete: :nilify) —
      # certificates are independent objects that can be re-bound to another
      # proxy user — but an unbound one authenticates as nobody.
      assert {:error, :unassigned} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      assert {:ok, reloaded} =
               Ash.get(ProxyClientCertificate, cert.id, authorize?: false, tenant: ctx.tenant.id)

      assert reloaded.proxy_user_id == nil
    end
  end

  describe "a raising load is contained (never takes the app down)" do
    test "refresh/0 keeps the loaded table, returns :ok, and leaves the store alive", ctx do
      register!(ctx)
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      store_pid = Process.whereis(@store)

      # The test env runs at `level: :none`, so nothing reaches capture_log
      # without a module-scoped level (same mechanism and reason as
      # pkcs12_test). Module-scoped rather than `Logger.configure/1` so this
      # stays local to the store.
      Logger.put_module_level(ProxyClientCertStore, :error)
      on_exit(fn -> Logger.delete_module_level(ProxyClientCertStore) end)

      # The load must RAISE here, not return {:error, _} — that is the whole
      # point. In production the trigger was a dev hot-recompile purging
      # ProxyUser mid-reload (`Ash.Query.load(:proxy_user)` raised
      # ArgumentError); four crashes in 35ms exhausted the supervisor's
      # restart intensity, because init/1 re-runs the load on every restart,
      # and the whole application exited. Any throw out of the load has to be
      # contained, whatever threw.
      #
      # Staged through the module's `:loader` seam. The sandbox cannot stand
      # in for it: it hands every process a connection, so the read succeeds
      # and the rescue is never reached.
      Application.put_env(:alternera_proxy, @config_key,
        refresh_interval_ms: :disabled,
        loader: fn -> raise ArgumentError, "simulated purge of a loaded resource" end
      )

      # Without the rescue this call does not return — it kills the caller.
      log = capture_log(fn -> assert :ok = ProxyClientCertStore.refresh() end)

      assert log =~ "[ProxyClientCertStore] refresh raised"
      assert log =~ "keeping the previously loaded table"

      # Containment: the entries loaded before the failure are still served.
      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # ...and the raising loader is provably what ran, without relying on the
      # log at all: with the table emptied, a refresh that reached the DB would
      # repopulate it from the registration above. It stays empty.
      wipe_table!()
      capture_log(fn -> assert :ok = ProxyClientCertStore.refresh() end)
      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # The owner never restarted through any of it.
      assert Process.alive?(store_pid)
      assert Process.whereis(@store) == store_pid
    end
  end

  describe "boot load (handle_continue(:initial_load))" do
    test "a restarted store serves matches from its boot load, not the first tick", ctx do
      register!(ctx)

      # Periodic tick far beyond this test's lifetime: if the match succeeds
      # after the restart, it came from the BOOT load. ⚠️ This is the file's
      # single allowed GenServer.stop (restart intensity, see moduledoc).
      Application.put_env(:alternera_proxy, @config_key, refresh_interval_ms: 600_000)

      old_pid = Process.whereis(@store)
      if old_pid, do: GenServer.stop(old_pid, :shutdown)

      assert {:ok, entry} = await_match(ctx.fx.client.cert_der),
             "restarted store never loaded the registration (boot load missing)"

      assert entry.proxy_user_id == ctx.proxy_user.id
    end

    test "the boot load runs on handle_continue, seeing all tenants", ctx do
      register!(ctx)
      wipe_table!()
      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # Direct call (runs in the test process — sandbox-visible without any
      # supervisor involvement): must repopulate the table.
      assert {:noreply, state} =
               ProxyClientCertStore.handle_continue(:initial_load, %{
                 interval: 600_000,
                 applied_epoch: nil
               })

      assert {:ok, _} = ProxyClientCertStore.match(ctx.fx.client.cert_der)

      # The applied snapshot stamps its epoch, which is what lets a later
      # refresh reject an older in-flight one.
      assert is_integer(state.applied_epoch)
    end

    test "with the periodic reload :disabled the boot load is skipped (sandbox safety)", ctx do
      register!(ctx)
      wipe_table!()

      assert {:noreply, _state} =
               ProxyClientCertStore.handle_continue(:initial_load, %{
                 interval: :disabled,
                 applied_epoch: nil
               })

      assert {:error, :unknown} = ProxyClientCertStore.match(ctx.fx.client.cert_der)
    end

    test "test env disables the periodic reload (and thereby the boot load)" do
      # config/test.exs must pin :disabled — a boot load at app start would
      # run with no sandbox owner and crash / pollute the test DB (the exact
      # constraint documented on ClientIdentityStore).
      assert Application.get_env(:alternera_proxy, @config_key)[:refresh_interval_ms] ==
               :disabled

      # The table itself still exists (init always creates it) — only the
      # loading is gated.
      assert :ets.info(@table) != :undefined
    end
  end
end
