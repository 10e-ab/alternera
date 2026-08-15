defmodule ReactiveProxy.Workers.CertificateExpiryCheckerTest do
  @moduledoc """
  T021 (028) — expiry-notification coverage for upstream mTLS client
  certificates (specs/028-upstream-mtls-client/tasks.md, contract test 7):

    * an active client certificate whose `valid_until` falls inside the
      30-day warning window produces a `:certificate_expiry` notification
      of the new `upstream_client_cert` type
    * deleting the certificate resolves (destroys) the notification on
      the next run

  T028 (029) — the same coverage for proxy-ingress client certificate
  registrations (`proxy_client_cert` type; links to the Proxy Users tab,
  where the Access Certificates section lives).

  Certificates cannot be uploaded already-expired (`certificate_expired`),
  so soon-expiring material is generated here with a validity window
  ending 10 days out.
  """
  use ReactiveProxy.DataCase, async: true

  require Ash.Query

  alias ReactiveProxy.Accounts.Notification
  alias ReactiveProxy.SSL.ProxyClientCertificate
  alias ReactiveProxy.SSL.UpstreamClientCertificate
  alias ReactiveProxy.TestHelpers
  alias ReactiveProxy.Workers.CertificateExpiryChecker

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
    assert [] = expiry_notifications(tenant, cert.id)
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
      assert [] = expiry_notifications(tenant, cert.id, "proxy_client_cert")
    end
  end
end
