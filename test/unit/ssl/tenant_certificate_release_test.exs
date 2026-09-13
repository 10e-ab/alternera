defmodule ReactiveProxy.SSL.TenantCertificateReleaseTest do
  @moduledoc """
  Pins `ReactiveProxy.SSL.Notifiers.ReleaseTenantCertificate`: the node-local
  cleanup that used to live only in the certificates tab now rides the
  `:deactivate` and `:destroy` actions, so every caller gets it.

  These tests drive the bare Ash actions — what the JSON:API routes
  (`PATCH /:id/deactivate`, `DELETE`) dispatch to, and what the MCP tools call
  (see `test/unit/mcp/tenant_certificate_tools_test.exs` for the tools
  themselves). Before this, those two interfaces left the deactivated CA's id
  in the settings cache, its minted leaves in the certificate cache, its key
  material on disk, and the "no active CA" notification unraised.
  """
  use ReactiveProxy.DataCase, async: true
  # `deactivate_tenant_certificate/1` reloads the settings cache synchronously,
  # which reads the active certificate inside SettingsCache itself.
  @moduletag :settings_cache_db

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxy.SSL.CertificateManager
  alias ReactiveProxy.SSL.Notifiers.ReleaseTenantCertificate
  alias ReactiveProxy.SSL.TenantCaProvisioner
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxy.SystemActor

  @test_ca_root "test/tmp/ssl"
  # The "no active CA — HTTPS is 100% passthrough" warning, as
  # `SSL.CaNotifications` files it.
  @no_active_ca_ref "no_active_ca"

  setup do
    ca_dir = Path.join(@test_ca_root, "release-#{System.unique_integer([:positive])}")
    certs_dir = Path.join(ca_dir, "certs")
    File.mkdir_p!(certs_dir)

    storage_paths = [
      ca_cert_file: Path.join(ca_dir, "ca-cert.pem"),
      ssl_certs_dir: certs_dir,
      ca_serial_file: Path.join(ca_dir, "ca-cert.srl"),
      ca_serial_backup_file: Path.join(ca_dir, "ca-cert.srl.backup")
    ]

    on_exit(fn -> File.rm_rf!(ca_dir) end)

    {:ok, _pid} = CertificateManager.start_test_instance(storage_paths)

    tenant = create_tenant()
    assert {:ok, cert} = TenantCaProvisioner.provision_default_ca(tenant.id, tenant.name)
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    %{
      ca_dir: ca_dir,
      storage_paths: storage_paths,
      tenant_id: tenant.id,
      cert: cert,
      cert_dir: Path.join([ca_dir, "tenants", tenant.id, "certificates", "cert-#{cert.id}"])
    }
  end

  describe ":deactivate" do
    test "drops the tenant's cached leaves and the cached active-CA id", ctx do
      # Intercepting a host puts its leaf paths on the ETS fast path, which
      # does not consult the active CA on a hit.
      assert {:ok, _cert_file, _key_file} =
               CertificateManager.get_certificate_for_domain("release.example.com", ctx.tenant_id)

      assert %{size: 1} = CertificateManager.cache_stats()
      assert Settings.get_active_certificate_id(ctx.tenant_id) == ctx.cert.id

      assert {:ok, _} = deactivate(ctx.cert, ctx.tenant_id)

      assert %{size: 0} = CertificateManager.cache_stats()
      # `:no_active_cert` is the settings cache's sentinel for "looked it up,
      # there is none" — so the reload really ran.
      assert Settings.get_active_certificate_id(ctx.tenant_id) == :no_active_cert

      # So the next CONNECT for that host tunnels blind instead of being
      # intercepted with a leaf the tenant no longer signs with.
      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("release.example.com", ctx.tenant_id)
    end

    test "raises the no-active-CA notification", ctx do
      refute ca_notification?(ctx.tenant_id)

      assert {:ok, _} = deactivate(ctx.cert, ctx.tenant_id)

      assert ca_notification?(ctx.tenant_id)
    end

    test "keeps the CA files on disk for reactivation", ctx do
      assert File.exists?(Path.join(ctx.cert_dir, "ca.pem"))

      assert {:ok, _} = deactivate(ctx.cert, ctx.tenant_id)

      assert File.exists?(Path.join(ctx.cert_dir, "ca.pem"))
    end
  end

  describe ":destroy" do
    test "is refused while the certificate is the tenant's active CA", ctx do
      assert {:error, %Ash.Error.Invalid{} = error} = destroy(ctx.cert, ctx.tenant_id)

      assert Exception.message(error) =~ "deactivate the certificate before deleting it"

      # Nothing happened: the row stands, its files stand, and the tenant still
      # has an active CA. Destroying it would drop the tenant to 100% HTTPS
      # passthrough without the warning a deactivation raises, which is why the
      # certificates tab has always hidden Delete on the active row.
      assert {:ok, %{active: true}} =
               Ash.get(TenantCertificate, ctx.cert.id,
                 actor: SystemActor.new(),
                 tenant: ctx.tenant_id
               )

      assert File.exists?(Path.join(ctx.cert_dir, "ca.pem"))
      assert Settings.get_active_certificate_id(ctx.tenant_id) == ctx.cert.id
    end

    test "is refused on the row's state, not the record the caller holds", ctx do
      # The struct says `active: false` while the row is the tenant's active
      # CA — what a caller that loaded before someone else activated this
      # certificate would hand in. The guard re-reads the row, so the delete
      # is refused rather than taking the live CA with it.
      stale = %{ctx.cert | active: false}

      assert {:error, %Ash.Error.Invalid{} = error} = destroy(stale, ctx.tenant_id)
      assert Exception.message(error) =~ "deactivate the certificate before deleting it"

      assert Settings.get_active_certificate_id(ctx.tenant_id) == ctx.cert.id
      assert File.exists?(Path.join(ctx.cert_dir, "ca.pem"))
    end

    test "removes the CA directory from disk", ctx do
      assert File.exists?(Path.join(ctx.cert_dir, "ca.pem"))
      assert File.exists?(Path.join(ctx.cert_dir, "ca-key.pem"))

      # Only an inactive CA can be destroyed (see above). Deliberately passes
      # the struct from setup, which still says `active: true`: the refusal
      # re-reads the row, so a caller holding a stale record is not punished
      # for it.
      assert {:ok, _} = deactivate(ctx.cert, ctx.tenant_id)
      assert :ok = destroy(ctx.cert, ctx.tenant_id)

      refute File.exists?(ctx.cert_dir)
    end

    test "drops the tenant's cached leaves and the cached active-CA id", ctx do
      assert {:ok, _, _} =
               CertificateManager.get_certificate_for_domain("gone.example.com", ctx.tenant_id)

      assert %{size: 1} = CertificateManager.cache_stats()

      # The deactivation the destroy now requires clears both itself, so seed
      # the fast path again afterwards: what is asserted below is the destroy's
      # own cleanup, not the deactivation's.
      assert {:ok, _} = deactivate(ctx.cert, ctx.tenant_id)
      cache_leaf!(ctx.tenant_id, "gone.example.com")
      assert %{size: 1} = CertificateManager.cache_stats()

      assert :ok = destroy(ctx.cert, ctx.tenant_id)

      assert %{size: 0} = CertificateManager.cache_stats()
      assert Settings.get_active_certificate_id(ctx.tenant_id) == :no_active_cert
      assert ca_notification?(ctx.tenant_id)

      assert {:error, :no_active_ca} =
               CertificateManager.get_certificate_for_domain("gone.example.com", ctx.tenant_id)
    end
  end

  describe "ca_release: :skip" do
    test "a marked changeset is left alone", ctx do
      assert {:ok, _, _} =
               CertificateManager.get_certificate_for_domain("kept.example.com", ctx.tenant_id)

      assert %{size: 1} = CertificateManager.cache_stats()

      # What `ActivateTenantCertificateExclusively` marks its sibling
      # bulk-deactivation with. Built by hand because the `[:atomic]` strategy
      # that bulk update runs under emits no per-record notification today —
      # the flag guards the day that changes (or a caller passes `notify?`).
      notification = %Ash.Notifier.Notification{
        resource: TenantCertificate,
        action: %{name: :deactivate},
        data: ctx.cert,
        changeset: %Ash.Changeset{
          resource: TenantCertificate,
          tenant: ctx.tenant_id,
          data: ctx.cert,
          context: %{ca_release: :skip}
        }
      }

      assert :ok = ReleaseTenantCertificate.notify(notification)

      assert %{size: 1} = CertificateManager.cache_stats()
      assert Settings.get_active_certificate_id(ctx.tenant_id) == ctx.cert.id
      refute ca_notification?(ctx.tenant_id)
    end
  end

  describe "activation's sibling deactivation" do
    test "does not raise the no-active-CA notification or purge the new CA's leaves", ctx do
      # A second CA to switch to. `:activate` bulk-deactivates the first one,
      # which must NOT be treated as an operator deactivating the tenant's CA.
      {:ok, other} =
        TenantCertificate.create(
          %{tenant_id: ctx.tenant_id, name: "Second CA", cert_type: :generated},
          actor: SystemActor.new(),
          tenant: ctx.tenant_id
        )

      assert {:ok, %{active: true}} =
               TenantCertificate.activate(other, actor: SystemActor.new(), tenant: ctx.tenant_id)

      # The tenant has an active CA throughout, so the warning must not stand.
      refute ca_notification?(ctx.tenant_id)
      assert Settings.get_active_certificate_id(ctx.tenant_id) == other.id
    end
  end

  defp deactivate(cert, tenant_id) do
    Ash.update(cert, %{}, action: :deactivate, actor: SystemActor.new(), tenant: tenant_id)
  end

  defp destroy(cert, tenant_id) do
    Ash.destroy(cert, actor: SystemActor.new(), tenant: tenant_id)
  end

  # The leaf paths an intercepted host leaves on the ETS fast path, seeded
  # directly: with no active CA there is nothing left to sign a real leaf with.
  defp cache_leaf!(tenant_id, hostname) do
    :ets.insert(
      CertificateManager.cache_table(),
      {{hostname, tenant_id}, "/tmp/#{hostname}.pem", "/tmp/#{hostname}-key.pem"}
    )
  end

  defp ca_notification?(tenant_id) do
    {:ok, notifications} =
      Notification.pending_for_tenant(tenant_id, actor: SystemActor.new(), tenant: tenant_id)

    Enum.any?(notifications, &(&1.reference_id == @no_active_ca_ref))
  end
end
