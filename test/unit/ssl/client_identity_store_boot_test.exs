defmodule AlterneraProxy.SSL.ClientIdentityStoreBootTest do
  @moduledoc """
  Boot-load contract for `AlterneraProxy.SSL.ClientIdentityStore`.

  Bug being pinned (observed live 2026-08-13): `init/1` created the ETS
  table EMPTY and scheduled only the first periodic reload
  (`refresh_interval_ms`, 30s default) — so for up to one full interval
  after every server (re)start, `select/2` returned `:none` for every
  host and ACTIVE identities were silently not presented to upstreams
  (dials failed `client_cert_required` despite a configured cert).

  Contract: when the periodic reload is enabled, the store loads all
  identities immediately after init via `handle_continue` (never
  blocking the supervisor); when the reload is `:disabled` (test env —
  no sandbox owner exists at app boot) the boot load is skipped exactly
  like the timer.

  `async: false` + non-async DataCase (shared sandbox): the restarted
  store's own process must see this test's rows. Exactly ONE supervisor
  restart in the whole file — repeated bounces trip the supervisor's
  restart intensity and escalate.
  """
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.SSL.ClientIdentityStore
  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  @store AlterneraProxy.SSL.ClientIdentityStore
  @config_key AlterneraProxy.SSL.ClientIdentityStore
  @table :upstream_client_identities

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    prev = Application.get_env(:alternera_proxy, @config_key)

    on_exit(fn ->
      case prev do
        nil -> Application.delete_env(:alternera_proxy, @config_key)
        val -> Application.put_env(:alternera_proxy, @config_key, val)
      end
    end)

    {:ok, fx: fx, tenant: tenant}
  end

  defp create_cert!(tenant, fx, host) do
    UpstreamClientCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "boot-#{System.unique_integer([:positive])}",
        cert_pem: fx.client.cert_pem,
        chain_pem: fx.client.chain_pem,
        key_pem: fx.client.key_pem_plain,
        host_patterns: [host]
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create!()
  end

  # Simulate the post-boot state: table exists but is EMPTY (the create's
  # write hook has already populated it, which would mask a missing boot
  # load). async: false — nothing else races the shared table.
  defp wipe_table!, do: :ets.delete_all_objects(@table)

  defp await_selection(tenant_id, host, waited_ms \\ 0) do
    case ClientIdentityStore.select(tenant_id, host) do
      {:ok, identity} ->
        {:ok, identity}

      :none when waited_ms < 2_000 ->
        Process.sleep(25)
        await_selection(tenant_id, host, waited_ms + 25)

      other ->
        other
    end
  end

  test "a restarted store serves selections from its boot load, not the first tick", %{
    fx: fx,
    tenant: tenant
  } do
    cert = create_cert!(tenant, fx, "bootload.example.com")

    # Periodic tick far beyond this test's lifetime: if the selection
    # appears after the restart, it came from the BOOT load.
    Application.put_env(:alternera_proxy, @config_key, refresh_interval_ms: 600_000)

    old_pid = Process.whereis(@store)
    if old_pid, do: GenServer.stop(old_pid, :shutdown)

    assert {:ok, identity} = await_selection(tenant.id, "bootload.example.com"),
           "restarted store never loaded the active identity (boot load missing)"

    assert identity.fingerprint_sha256 == cert.fingerprint_sha256
  end

  test "the boot load runs on handle_continue, seeing all tenants", %{fx: fx, tenant: tenant} do
    _cert = create_cert!(tenant, fx, "continueload.example.com")
    wipe_table!()
    assert :none = ClientIdentityStore.select(tenant.id, "continueload.example.com")

    # Direct call (runs in the test process — sandbox-visible without any
    # supervisor involvement): must repopulate the table.
    assert {:noreply, _state} =
             ClientIdentityStore.handle_continue(:initial_load, %{interval: 600_000})

    assert {:ok, _identity} = ClientIdentityStore.select(tenant.id, "continueload.example.com")
  end

  test "with the periodic reload :disabled the boot load is skipped (sandbox safety)", %{
    fx: fx,
    tenant: tenant
  } do
    _cert = create_cert!(tenant, fx, "nobootload.example.com")
    wipe_table!()

    assert {:noreply, _state} =
             ClientIdentityStore.handle_continue(:initial_load, %{interval: :disabled})

    assert :none = ClientIdentityStore.select(tenant.id, "nobootload.example.com")
  end
end
