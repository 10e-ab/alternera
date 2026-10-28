defmodule AlterneraProxy.Workers.CertificateExpiryCheckerTest do
  @moduledoc """
  T021 (028) — expiry-notification coverage for upstream mTLS client
  certificates (specs/028-upstream-mtls-client/tasks.md, contract test 7):

    * an active client certificate whose `valid_until` falls inside the
      30-day warning window produces a `:certificate_expiry` notification
      of the new `upstream_client_cert` type
    * deleting the certificate resolves the notification on the next run
      (marked recovered and kept as history, not destroyed)

  T028 (029) — the same coverage for proxy-ingress client certificate
  registrations (`proxy_client_cert` type; links to the Proxy Users tab,
  where the Access Certificates section lives).

  Certificates cannot be uploaded already-expired (`certificate_expired`),
  so soon-expiring material is generated here with a validity window
  ending 10 days out.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Accounts.Notification
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Monitoring.SystemNotifications
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.EndpointCertificateProvisioner, as: Provisioner
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.UpstreamClientCertificate
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Workers.CertificateExpiryChecker

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant}
  end

  # A fresh identity whose leaf expires `days_left` days from now. (The
  # shared MtlsFixtures chain can't be used here: pkix_test_data's DEFAULT
  # validity is only ~7 days, which is already inside the warning window.)
  defp expiring_in_params(days_left) do
    today = Date.utc_today()
    validity = {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, days_left))}

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [{:key, {:rsa, 2048, 65_537}}, {:validity, validity}]
      })

    {key_type, key_der} = suite[:key]
    key_entity = :public_key.der_decode(key_type, key_der)

    %{
      name: "soon-expiring-#{System.unique_integer([:positive])}",
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      key_pem: :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)]),
      host_patterns: ["expiring.example.com"]
    }
  end

  defp create_cert!(tenant, params) do
    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, params, tenant: tenant.id, authorize?: false)
    |> Ash.create!()
  end

  defp run_checker! do
    assert :ok = CertificateExpiryChecker.perform(%Oban.Job{args: %{}})
  end

  defp expiry_notifications(tenant, cert_id, type \\ "upstream_client_cert") do
    reference_id = "cert_expiry:#{type}:#{cert_id}"

    Notification
    |> Ash.Query.filter(reference_id == ^reference_id)
    |> Ash.read!(tenant: tenant.id, authorize?: false)
  end

  # T028 helper — a proxy-ingress registration whose leaf expires
  # `days_left` days out (public cert only, bound to a proxy user).
  defp create_proxy_client_cert!(tenant, days_left, overrides \\ %{}) do
    proxy_user = TestHelpers.create_proxy_user(tenant)

    params =
      Map.merge(
        %{
          name: "soon-expiring-access-#{System.unique_integer([:positive])}",
          cert_pem: expiring_in_params(days_left).cert_pem,
          proxy_user_id: proxy_user.id
        },
        overrides
      )

    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, params, tenant: tenant.id, authorize?: false)
    |> Ash.create!()
  end

  # Reverse-proxy server certificate whose leaf expires `days_left` days out.
  # `expiring_in_params/1` already yields the matching cert/key pair the shared
  # helper accepts as a prebuilt fixture.
  defp create_server_cert!(tenant, days_left) do
    {cert, _fixture} =
      ReverseProxyTestHelpers.create_server_certificate!(tenant,
        cert: expiring_in_params(days_left)
      )

    cert
  end

  test "client cert inside the warning window produces a notification of the new type", %{
    tenant: tenant
  } do
    cert = create_cert!(tenant, expiring_in_params(10))

    run_checker!()

    assert [notification] = expiry_notifications(tenant, cert.id)
    assert notification.category == :certificate_expiry
    assert notification.severity == :warning
    assert notification.title == "Certificate Expiring"
    assert notification.message =~ "client certificate"
    assert notification.message =~ cert.name
    assert notification.metadata["cert_type"] == "upstream_client_cert"
    assert notification.metadata["cert_id"] == cert.id
  end

  test "inside the 7-day error threshold the severity escalates", %{tenant: tenant} do
    cert = create_cert!(tenant, expiring_in_params(3))

    run_checker!()

    assert [notification] = expiry_notifications(tenant, cert.id)
    assert notification.severity == :error
  end

  test "a certificate far from expiry produces no notification", %{tenant: tenant} do
    cert = create_cert!(tenant, %{expiring_in_params(365) | name: "long-lived"})

    run_checker!()

    assert [] = expiry_notifications(tenant, cert.id)
  end

  test "deleting the certificate resolves the notification", %{tenant: tenant} do
    cert = create_cert!(tenant, expiring_in_params(10))

    run_checker!()
    assert [_notification] = expiry_notifications(tenant, cert.id)

    cert
    |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, authorize?: false)
    |> Ash.destroy!()

    run_checker!()
    assert [%{resolved_at: resolved_at}] = expiry_notifications(tenant, cert.id)
    assert resolved_at != nil
  end

  # The checker runs every 4 hours and a certificate sits in the warning
  # window for 30 days. Counting every successful upsert as a change meant a
  # broadcast on each of those runs — a LiveView reload carrying identical
  # text. Only a genuine change counts now.
  test "a second run with nothing changed does not broadcast", %{tenant: tenant} do
    create_cert!(tenant, expiring_in_params(10))
    run_checker!()

    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "notifications:#{tenant.id}")

    run_checker!()

    refute_receive {:notifications_updated, _}, 100
  end

  describe "acknowledged notifications" do
    # The upsert is refused against an acknowledged row (upsert_condition
    # acknowledged == false), which ash_postgres raises as StaleRecord. That
    # is the acknowledgement working, not a failure — logging it would put an
    # error in logs/error.log on every run, forever, indistinguishable from a
    # real database problem.
    test "an ongoing condition stays silenced without an error log", %{tenant: tenant} do
      cert = create_cert!(tenant, expiring_in_params(10))
      run_checker!()

      [notification] = expiry_notifications(tenant, cert.id)
      acknowledge!(notification, tenant)

      # The test env silences Logger entirely, so raise the level or the
      # assertion below passes without proving anything — for these two modules
      # only. This file is async, and the primary level is global: raising it
      # dumps every concurrently-running test's logs into the suite output.
      audible = [
        AlterneraProxy.Workers.CertificateExpiryChecker,
        AlterneraProxy.Monitoring.SystemNotifications
      ]

      Enum.each(audible, &Logger.put_module_level(&1, :info))

      log =
        try do
          ExUnit.CaptureLog.capture_log(fn -> run_checker!() end)
        after
          Enum.each(audible, &Logger.delete_module_level/1)
        end

      refute log =~ "Failed to create notification"

      assert [still] = expiry_notifications(tenant, cert.id)
      assert still.acknowledged
    end

    # The trap this closes: acknowledging silenced the row, the sweep skipped
    # acknowledged rows, so the silenced row survived the certificate being
    # renewed. When the renewed certificate later neared expiry the upsert hit
    # that row and was refused — the operator was never told again.
    test "a renewed certificate that later nears expiry notifies again", %{tenant: tenant} do
      cert = create_cert!(tenant, expiring_in_params(10))
      run_checker!()

      [notification] = expiry_notifications(tenant, cert.id)
      acknowledge!(notification, tenant)

      # The certificate leaves the expiring set (deactivated here; a renewal
      # does the same), so the run marks the notification recovered.
      # Thread the returned record: Ash compares against the struct it is
      # given, so reactivating a stale `active: true` copy is a silent no-op.
      deactivated = set_active!(cert, false, tenant)
      run_checker!()

      assert [recovered] = expiry_notifications(tenant, cert.id)
      assert recovered.resolved_at != nil

      # The same certificate is expiring again.
      reactivated = set_active!(deactivated, true, tenant)
      assert reactivated.active, "precondition: the cert must be back in the expiring set"
      run_checker!()

      assert [revived] = expiry_notifications(tenant, cert.id)
      assert revived.resolved_at == nil
      assert revived.acknowledged == false, "a recurrence must be visible again"
    end

    test "recovery keeps the row as history rather than deleting it", %{tenant: tenant} do
      cert = create_cert!(tenant, expiring_in_params(10))
      run_checker!()
      assert [_notification] = expiry_notifications(tenant, cert.id)

      set_active!(cert, false, tenant)
      run_checker!()

      assert [recovered] = expiry_notifications(tenant, cert.id)
      assert recovered.resolved_at != nil
    end
  end

  # The proxy-client registration test deletes its cert outright; the row is
  # kept as recovered history rather than removed.

  defp acknowledge!(notification, tenant) do
    user = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    Ash.update!(notification, %{acknowledged_by_id: user.id},
      action: :acknowledge,
      tenant: tenant.id,
      authorize?: false
    )
  end

  defp set_active!(cert, active?, tenant) do
    action = if active?, do: :activate, else: :deactivate

    cert
    |> Ash.Changeset.for_update(action, %{}, tenant: tenant.id, authorize?: false)
    |> Ash.update!()
  end

  describe "proxy client certificates (T028, feature 029)" do
    test "an active registration inside the warning window produces a proxy_client_cert notification",
         %{tenant: tenant} do
      cert = create_proxy_client_cert!(tenant, 10)

      run_checker!()

      assert [notification] = expiry_notifications(tenant, cert.id, "proxy_client_cert")
      assert notification.category == :certificate_expiry
      assert notification.severity == :warning
      assert notification.title == "Certificate Expiring"
      assert notification.message =~ "Access certificate"
      assert notification.message =~ cert.name
      assert notification.metadata["cert_type"] == "proxy_client_cert"
      assert notification.metadata["cert_id"] == cert.id
      assert notification.link == "/tenants/#{tenant.id}?tenants_tab=proxy"
    end

    test "inside the 7-day error threshold the severity escalates", %{tenant: tenant} do
      cert = create_proxy_client_cert!(tenant, 3)

      run_checker!()

      assert [notification] = expiry_notifications(tenant, cert.id, "proxy_client_cert")
      assert notification.severity == :error
    end

    test "a deactivated registration produces no notification", %{tenant: tenant} do
      cert = create_proxy_client_cert!(tenant, 10)

      cert
      |> Ash.Changeset.for_update(:deactivate, %{}, tenant: tenant.id, authorize?: false)
      |> Ash.update!()

      run_checker!()

      assert [] = expiry_notifications(tenant, cert.id, "proxy_client_cert")
    end

    test "deleting the registration resolves the notification", %{tenant: tenant} do
      cert = create_proxy_client_cert!(tenant, 10)

      run_checker!()
      assert [_notification] = expiry_notifications(tenant, cert.id, "proxy_client_cert")

      cert
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, authorize?: false)
      |> Ash.destroy!()

      run_checker!()

      assert [%{resolved_at: resolved_at}] =
               expiry_notifications(tenant, cert.id, "proxy_client_cert")

      assert resolved_at != nil
    end
  end

  describe "reverse-proxy server certificates (feature 026)" do
    test "a certificate inside the warning window produces a server_cert notification",
         %{tenant: tenant} do
      cert = create_server_cert!(tenant, 10)

      run_checker!()

      assert [notification] = expiry_notifications(tenant, cert.id, "server_cert")
      assert notification.category == :certificate_expiry
      assert notification.severity == :warning
      assert notification.message =~ "Server certificate"
      assert notification.message =~ cert.name
      assert notification.metadata["cert_type"] == "server_cert"
      assert notification.metadata["cert_id"] == cert.id
      assert notification.link == "/tenants/#{tenant.id}?tenants_tab=reverse_sites"
    end

    test "inside the 7-day error threshold the severity escalates", %{tenant: tenant} do
      cert = create_server_cert!(tenant, 3)

      run_checker!()

      assert [notification] = expiry_notifications(tenant, cert.id, "server_cert")
      assert notification.severity == :error
    end

    test "a certificate far from expiry produces no notification", %{tenant: tenant} do
      cert = create_server_cert!(tenant, 365)

      run_checker!()

      assert [] = expiry_notifications(tenant, cert.id, "server_cert")
    end

    test "deleting the certificate resolves the notification", %{tenant: tenant} do
      cert = create_server_cert!(tenant, 10)

      run_checker!()
      assert [_notification] = expiry_notifications(tenant, cert.id, "server_cert")

      cert
      |> Ash.Changeset.for_destroy(:destroy, %{}, tenant: tenant.id, authorize?: false)
      |> Ash.destroy!()

      run_checker!()
      assert [%{resolved_at: resolved_at}] = expiry_notifications(tenant, cert.id, "server_cert")
      assert resolved_at != nil
    end

    test "without the reverse-proxy license the finder is skipped and a stale warning is retired",
         %{tenant: tenant} do
      cert = create_server_cert!(tenant, 10)

      run_checker!()
      assert [_notification] = expiry_notifications(tenant, cert.id, "server_cert")

      # License lapses: the tab the link points at is hidden and the cert can
      # no longer be deleted, so the checker must stop reporting it — and
      # retire the warning it already wrote — rather than nag forever.
      global = Application.get_env(:alternera_proxy, :features, %{})
      Licensing.put_test_override(:features, Map.put(global, :reverse_proxy, false))

      run_checker!()
      assert [%{resolved_at: resolved_at}] = expiry_notifications(tenant, cert.id, "server_cert")
      assert resolved_at != nil
    end
  end

  describe "endpoint certificate (029 — installation-scoped)" do
    # The secure-ingress endpoint certificate belongs to the INSTALLATION, not
    # a tenant, so its notification carries `tenant_id: nil` and is read
    # without a tenant. That is the whole point of the type: it is the one
    # certificate here whose expiry takes the proxy down for every tenant at
    # once, and nothing in the per-tenant loop could ever have found it.
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "expiry_endpoint_cert_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)
      Provisioner.put_test_storage_dir(tmp_dir)
      :ok
    end

    test "an endpoint certificate inside the warning window notifies the installation" do
      cert = create_endpoint_cert!(10)

      run_checker!()

      assert [notification] = installation_expiry_notifications(cert.id)

      assert notification.tenant_id == nil,
             "an installation-wide certificate must not be attributed to a tenant"

      assert notification.severity == :warning
      assert notification.message =~ "Endpoint certificate"
      assert notification.message =~ "expires in"
    end

    test "running twice does not duplicate the notification" do
      # Regression: the create action upserts on [:tenant_id, :reference_id],
      # and Postgres treats NULLs as distinct — so without NULLS NOT DISTINCT
      # on that index every daily run would insert another row.
      cert = create_endpoint_cert!(10)

      run_checker!()
      run_checker!()

      assert [_only_one] = installation_expiry_notifications(cert.id)
    end

    test "inside the 7-day error threshold the severity escalates" do
      cert = create_endpoint_cert!(3)

      run_checker!()

      assert [%{severity: :error}] = installation_expiry_notifications(cert.id)
    end

    test "a certificate far from expiry produces no notification" do
      cert = create_endpoint_cert!(90)

      run_checker!()

      assert [] = installation_expiry_notifications(cert.id)
    end

    test "the notification links to a route that actually exists" do
      # The worker hardcodes this path (matching the file's existing
      # cert_link/2 style), so nothing would otherwise catch the link rotting
      # if the super-admin route is renamed — the notification would just
      # quietly 404 the one person meant to act on it.
      cert = create_endpoint_cert!(10)
      run_checker!()

      assert [%{link: link}] = installation_expiry_notifications(cert.id)
      assert is_binary(link)

      # The link carries the tab as a query param (?admin_tab=notifications),
      # which route_info/4 does not accept — it matches on path alone.
      path = URI.parse(link).path

      assert %{route: _} =
               Phoenix.Router.route_info(AlterneraProxyWeb.Router, "GET", path, "localhost"),
             "the expiry notification links to #{link}, whose path matches no route"

      assert URI.decode_query(URI.parse(link).query || "")["admin_tab"] == "notifications",
             "the link must open the Admin Panel on the notifications tab, not its default one"
    end

    test "with no active certificate at all, a stale warning is still resolved" do
      # The branch that runs when the certificate has been removed outright
      # rather than merely deactivated. It reaches the sweep through a
      # different path, and its correctness used to hinge on telling Ash's
      # "no rows" error apart from a real read failure — get that wrong and a
      # warning about a certificate that no longer exists never goes away.
      refute active_endpoint_certificate_exists?(),
             "precondition: this test needs no active endpoint certificate"

      orphan_id = Ecto.UUID.generate()
      create_installation_notification!("cert_expiry:endpoint_cert:#{orphan_id}")

      assert [_stale] = installation_expiry_notifications(orphan_id)

      run_checker!()

      assert [%{resolved_at: resolved_at}] = installation_expiry_notifications(orphan_id)
      assert resolved_at != nil
    end

    test "the sweep leaves installation notifications from other producers alone" do
      # `active_refs` only ever describes the endpoint certificate, so the
      # sweep must key on the endpoint-certificate reference prefix. Without
      # that, any future installation-wide certificate's notification would be
      # deleted by the next endpoint run simply for being installation-scoped.
      other = create_installation_notification!("cert_expiry:some_future_installation_cert:xyz")

      run_checker!()

      assert {:ok, _} = Ash.get(Notification, other.id, authorize?: false),
             "a notification this check does not own must survive its sweep"
    end

    # This certificate fronts the port for every tenant, so a super admin
    # watching the banner must not have to reload to learn it is expiring.
    test "raising and resolving it announces on the installation topic" do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, SystemNotifications.topic())

      cert = create_endpoint_cert!(10)
      run_checker!()
      assert_receive {:notifications_updated, :installation}

      cert
      |> Ash.Changeset.for_update(:deactivate, %{}, authorize?: false)
      |> Ash.update!()

      run_checker!()
      assert_receive {:notifications_updated, :installation}
    end

    test "deactivating the certificate resolves the notification" do
      cert = create_endpoint_cert!(10)

      run_checker!()
      assert [_notification] = installation_expiry_notifications(cert.id)

      cert
      |> Ash.Changeset.for_update(:deactivate, %{}, authorize?: false)
      |> Ash.update!()

      run_checker!()

      assert [%{resolved_at: resolved_at}] = installation_expiry_notifications(cert.id),
             "a certificate that no longer serves the port must not keep warning"

      assert resolved_at != nil, "the row is kept as history, marked recovered"
    end
  end

  describe "operator-supplied endpoint certificate (SECURE_INGRESS_CERTFILE)" do
    # With the operator's files configured, `SecureIngress` serves THOSE and
    # never the generated `EndpointCertificate` row. The checker has to follow
    # it: the row is not what takes the port down when it lapses.
    #
    # The config is overridden through ScopedEnv, for this process only, so
    # the file stays async.
    setup do
      tmp_dir =
        Path.join(System.tmp_dir!(), "expiry_operator_cert_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)
      Provisioner.put_test_storage_dir(tmp_dir)

      certfile = Path.join(tmp_dir, "operator.pem")
      keyfile = Path.join(tmp_dir, "operator-key.pem")

      AlterneraProxy.ScopedEnv.put_test_override(
        :secure_ingress,
        Keyword.merge(Application.get_env(:alternera_proxy, :secure_ingress, []),
          certfile: certfile,
          keyfile: keyfile
        )
      )

      {:ok, certfile: certfile, keyfile: keyfile}
    end

    test "the served certificate inside the warning window notifies, named by its file", ctx do
      write_operator_cert!(ctx, 10)

      run_checker!()

      assert [notification] = installation_expiry_notifications("operator_supplied")
      assert notification.tenant_id == nil
      assert notification.severity == :warning
      assert notification.message =~ "Endpoint certificate"
      assert notification.message =~ ctx.certfile
      assert notification.message =~ "expires in"
    end

    test "inside the 7-day error threshold the severity escalates", ctx do
      write_operator_cert!(ctx, 3)

      run_checker!()

      assert [%{severity: :error}] = installation_expiry_notifications("operator_supplied")
    end

    test "the unused generated certificate is not reported, however close to expiry", ctx do
      write_operator_cert!(ctx, 90)
      generated = create_endpoint_cert!(10)

      run_checker!()

      assert [] = installation_expiry_notifications("operator_supplied")

      assert [] = installation_expiry_notifications(generated.id),
             "the generated row is not what the port serves while operator files are configured"
    end

    test "a warning raised for the generated certificate is retired once operator files serve",
         ctx do
      write_operator_cert!(ctx, 90)
      generated = create_endpoint_cert!(10)
      create_installation_notification!("cert_expiry:endpoint_cert:#{generated.id}")

      run_checker!()

      assert [%{resolved_at: resolved_at}] = installation_expiry_notifications(generated.id)
      assert resolved_at != nil
    end

    test "rotating the file resolves the notification on the next run", ctx do
      write_operator_cert!(ctx, 10)
      run_checker!()
      assert [%{resolved_at: nil}] = installation_expiry_notifications("operator_supplied")

      write_operator_cert!(ctx, 90)
      run_checker!()

      assert [%{resolved_at: resolved_at}] =
               installation_expiry_notifications("operator_supplied")

      assert resolved_at != nil, "the row is kept as history, marked recovered"
    end

    test "an unreadable file is logged and leaves a standing warning alone", ctx do
      write_operator_cert!(ctx, 10)
      run_checker!()
      assert [%{resolved_at: nil}] = installation_expiry_notifications("operator_supplied")

      File.rm!(ctx.certfile)

      # The test env silences Logger entirely; raise the level for this module
      # only (the primary level is global and this file is async).
      Logger.put_module_level(CertificateExpiryChecker, :error)

      log =
        try do
          ExUnit.CaptureLog.capture_log(fn -> run_checker!() end)
        after
          Logger.delete_module_level(CertificateExpiryChecker)
        end

      assert log =~ "Failed to read the endpoint certificate"
      assert log =~ ctx.certfile

      assert [%{resolved_at: nil}] = installation_expiry_notifications("operator_supplied"),
             "not being able to look is not evidence that the certificate is fine"
    end
  end

  # The expiry check reads only the certificate; the key file just has to be
  # configured for `SecureIngress.configured_cert_paths/0` to honour the pair.
  defp write_operator_cert!(%{certfile: certfile, keyfile: keyfile}, days_left) do
    params = expiring_in_params(days_left)
    File.write!(certfile, params.cert_pem)
    File.write!(keyfile, params.key_pem)
  end

  # Mint + activate an endpoint certificate expiring `days_left` days out.
  # Installation-wide, so no tenant anywhere in this helper.
  defp create_endpoint_cert!(days_left) do
    {:ok, cert} =
      Provisioner.generate_and_persist(
        hostnames: ["proxy.test.local"],
        validity_days: days_left
      )

    {:ok, active} = Provisioner.activate(cert)
    active
  end

  defp active_endpoint_certificate_exists? do
    AlterneraProxy.SSL.EndpointCertificate
    |> Ash.Query.filter(active == true)
    |> Ash.read!(authorize?: false)
    |> Enum.any?()
  end

  # An installation-scoped notification in the shape the checker writes, used
  # to stand in for one left behind by an earlier run.
  defp create_installation_notification!(reference_id) do
    Notification
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: nil,
      category: :certificate_expiry,
      severity: :warning,
      title: "Certificate Expiring",
      message: "left over from an earlier run",
      reference_id: reference_id
    })
    |> Ash.create!(authorize?: false)
  end

  # Read without a `tenant:` option — what `global? true` on Notification
  # enables, and the only way to see a nil-tenant row.
  defp installation_expiry_notifications(cert_id) do
    reference_id = "cert_expiry:endpoint_cert:#{cert_id}"

    Notification
    |> Ash.Query.filter(reference_id == ^reference_id)
    |> Ash.read!(authorize?: false)
  end
end
