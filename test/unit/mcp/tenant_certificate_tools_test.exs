defmodule ReactiveProxy.Mcp.TenantCertificateToolsTest do
  @moduledoc """
  Regression guard (audit finding 8) for the MCP `activate_tenant_certificate`
  tool: it used to call `Ash.update(cert, %{}, action: :activate)` directly,
  which raised on the tenant's partial unique index
  (`unique_active_per_tenant`) the moment a second certificate for the same
  tenant was activated — the tool could never switch a tenant's active CA.

  `:activate` now handles exclusivity, disk materialization, and the settings
  cache refresh itself (`ReactiveProxy.SSL.Changes.ActivateTenantCertificateExclusively`),
  so the MCP tool inherits the fix for free. This pins that the tool succeeds
  when another certificate is already active, and that both the resource's
  own "active" pointer and the (synchronously-refreshed) settings cache agree
  on the new certificate afterwards.

  The `deactivate_tenant_certificate` and `delete_tenant_certificate` tools had
  the mirror-image gap: they ran the bare Ash action, so the deactivated CA
  stayed in the settings cache and in the leaf-certificate cache (CONNECTs went
  on being intercepted with it) and a deleted CA left its key material on disk.
  `ReactiveProxy.SSL.Notifiers.ReleaseTenantCertificate` now carries that
  cleanup on the actions themselves; the tests below pin that the tools get it.
  """
  use ReactiveProxy.DataCase, async: true
  # The active-certificate lookup used to assert the settings-cache refresh is
  # a DB read performed inside SettingsCache itself (see
  # `test/unit/ssl/certificate_manager_test.exs`).
  @moduletag :settings_cache_db

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.Mcp.CertificateTools
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxy.TestHelpers

  defp system, do: ReactiveProxy.SystemActor.new()
  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run(action, args, tenant, role \\ :tenant_admin) do
    CertificateTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(role), tenant: tenant.id)
    |> Ash.run_action()
  end

  # Bare row (no ca_cert_pem/ca_key_pem_encrypted) — exercises the "skip disk
  # materialization" path in the activate change, same as
  # `test/contract/settings_cache_active_certificate_test.exs`.
  defp create_cert!(tenant, name) do
    {:ok, cert} =
      TenantCertificate.create(
        %{tenant_id: tenant.id, name: name, cert_type: :generated},
        actor: system(),
        tenant: tenant.id
      )

    cert
  end

  setup do
    tenant = TestHelpers.create_tenant()
    %{tenant: tenant}
  end

  # Named setup for the tools whose cleanup touches the certificate cache and
  # the SSL directory: an isolated manager (unique GenServer + ETS table) under
  # its own temp root, so nothing here reaches the global singleton.
  defp isolated_manager(_ctx) do
    ca_dir = Path.join("test/tmp/ssl", "mcp-cert-#{System.unique_integer([:positive])}")
    certs_dir = Path.join(ca_dir, "certs")
    File.mkdir_p!(certs_dir)
    on_exit(fn -> File.rm_rf!(ca_dir) end)

    {:ok, _pid} =
      CertificateManager.start_test_instance(
        ca_cert_file: Path.join(ca_dir, "ca-cert.pem"),
        ssl_certs_dir: certs_dir,
        ca_serial_file: Path.join(ca_dir, "ca-cert.srl"),
        ca_serial_backup_file: Path.join(ca_dir, "ca-cert.srl.backup")
      )

    %{ca_dir: ca_dir}
  end

  # The leaf paths an intercepted host leaves on the ETS fast path. Seeded
  # directly because these rows carry no CA to sign a real leaf with.
  defp cache_leaf!(tenant_id, hostname) do
    :ets.insert(
      CertificateManager.cache_table(),
      {{hostname, tenant_id}, "/tmp/#{hostname}.pem", "/tmp/#{hostname}-key.pem"}
    )
  end

  defp cert_dir(ca_dir, tenant_id, cert_id) do
    Path.join([ca_dir, "tenants", tenant_id, "certificates", "cert-#{cert_id}"])
  end

  describe "activate_tenant_certificate" do
    test "switches the active certificate when another is already active", %{tenant: tenant} do
      cert_a = create_cert!(tenant, "CA A")
      cert_b = create_cert!(tenant, "CA B")

      assert {:ok, %{active: true, id: id_a}} =
               run(:activate_tenant_certificate, %{certificate_id: cert_a.id}, tenant)

      assert id_a == cert_a.id

      # This used to raise the unique-index violation instead of switching.
      assert {:ok, %{active: true, id: id_b}} =
               run(:activate_tenant_certificate, %{certificate_id: cert_b.id}, tenant)

      assert id_b == cert_b.id

      assert {:ok, active} =
               TenantCertificate.get_active_for_tenant(%{tenant_id: tenant.id},
                 actor: system(),
                 tenant: tenant.id
               )

      assert active.id == cert_b.id

      # The settings cache refresh triggered by the activate change is an
      # async cast; force it synchronous before asserting.
      SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      assert Settings.get_active_certificate_id(tenant.id) == cert_b.id
    end

    test "unknown certificate id → error", %{tenant: tenant} do
      assert {:error, _} =
               run(:activate_tenant_certificate, %{certificate_id: Ash.UUID.generate()}, tenant)
    end

    test "denied for non-admin roles", %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant, role)
      end
    end
  end

  describe "deactivate_tenant_certificate" do
    setup :isolated_manager

    test "clears the settings cache and the tenant's cached leaves", %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert Settings.get_active_certificate_id(tenant.id) == cert.id

      cache_leaf!(tenant.id, "mcp-deactivate.example.com")
      assert %{size: 1} = CertificateManager.cache_stats()

      assert {:ok, %{active: false}} =
               run(:deactivate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      # Both used to survive the tool: the tenant page said "no active CA"
      # while CONNECTs for cached hosts were still intercepted.
      assert Settings.get_active_certificate_id(tenant.id) == :no_active_cert
      assert %{size: 0} = CertificateManager.cache_stats()
    end
  end

  describe "delete_tenant_certificate" do
    setup :isolated_manager

    test "removes the CA directory and clears the caches", %{tenant: tenant, ca_dir: ca_dir} do
      cert = create_cert!(tenant, "CA")

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      # The row is bare, so the activation skipped disk materialization; stand
      # in for the CA files the real path would have written.
      dir = cert_dir(ca_dir, tenant.id, cert.id)
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "ca.pem"), "not-a-real-ca")
      File.write!(Path.join(dir, "ca-key.pem"), "not-a-real-key")

      # An active CA cannot be deleted (see below), and this test is about what
      # the delete itself cleans up — so seed the leaf cache afterwards.
      assert {:ok, %{active: false}} =
               run(:deactivate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      cache_leaf!(tenant.id, "mcp-delete.example.com")

      assert {:ok, %{deleted: true}} =
               run(:delete_tenant_certificate, %{certificate_id: cert.id}, tenant)

      # The key material used to be left behind on every node.
      refute File.exists?(dir)
      assert Settings.get_active_certificate_id(tenant.id) == :no_active_cert
      assert %{size: 0} = CertificateManager.cache_stats()
    end

    test "refuses the active certificate and says what to do", %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      # What the MCP client is handed: the tool's own sentence, carrying the
      # validation's stable code, wrapped by `Ash.run_action/1`. The tool used
      # to delete the active CA outright, dropping the tenant to full HTTPS
      # passthrough without saying so; the certificates tab has always hidden
      # Delete on that row.
      assert {:error, %Ash.Error.Unknown{errors: [%{error: message}]}} =
               run(:delete_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert message =~ "invalid_changes: deactivate the certificate before deleting it"

      assert {:ok, %{active: true}} =
               Ash.get(TenantCertificate, cert.id,
                 actor: system(),
                 tenant: tenant.id,
                 not_found_error?: false
               )
    end
  end

  describe "the no-active-CA warning" do
    setup :isolated_manager

    test "is raised by deactivating through the tool and resolved by activating",
         %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert [] = no_active_ca_notifications(tenant.id)

      assert {:ok, %{active: false}} =
               run(:deactivate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert [notification] = no_active_ca_notifications(tenant.id)
      assert notification.title =~ "No active CA"

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert [] = no_active_ca_notifications(tenant.id)
    end

    test "is left standing when the tool deletes the last certificate", %{tenant: tenant} do
      cert = create_cert!(tenant, "CA")

      assert {:ok, %{active: true}} =
               run(:activate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert {:ok, %{active: false}} =
               run(:deactivate_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert {:ok, %{deleted: true}} =
               run(:delete_tenant_certificate, %{certificate_id: cert.id}, tenant)

      assert [_warning] = no_active_ca_notifications(tenant.id)
    end
  end

  # The persistent "no active CA -> 100% passthrough" warning, by reference id
  # (see `ReactiveProxy.SSL.CaNotifications`).
  defp no_active_ca_notifications(tenant_id) do
    {:ok, notifications} =
      Notification.pending_for_tenant(tenant_id, actor: system(), tenant: tenant_id)

    Enum.filter(notifications, &(&1.reference_id == "no_active_ca"))
  end
end
