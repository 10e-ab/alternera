defmodule AlterneraProxyWeb.TenantShow.CertificateModalsUrlTest do
  @moduledoc """
  The tenant page's two certificate-details modals in the URL (spec 066):
  `certificate` on the Certificates tab and `ca_certificate` on the SSL
  Verification tab, each the certificate the modal shows. A click adds the
  parameter, a reload opens the modal again, Back closes it, and an id that
  is not one of this tenant's certificates opens nothing.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SSL.TenantCertificate
  alias AlterneraProxy.SSL.UpstreamCaCertificate

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, conn: log_in_user(conn, admin), tenant: tenant}
  end

  defp tenant_certificate(tenant) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    TenantCertificate.create!(
      %{
        tenant_id: tenant.id,
        name: "URL CA #{System.unique_integer([:positive])}",
        cert_type: :uploaded,
        common_name: "URL CA",
        valid_from: now,
        valid_until: DateTime.add(now, 365, :day)
      },
      actor: AlterneraProxy.SystemActor.new(),
      tenant: tenant.id
    )
  end

  defp ca_certificate(tenant) do
    unique = System.unique_integer([:positive])
    now = DateTime.utc_now()

    UpstreamCaCertificate.create!(
      %{
        tenant_id: tenant.id,
        name: "Corp Root #{unique}",
        cert_pem: "-----BEGIN CERTIFICATE-----\nMIIBtest\n-----END CERTIFICATE-----\n",
        subject: "CN=Corp Root #{unique}",
        issuer: "CN=Corp Root #{unique}",
        valid_from: now,
        valid_until: DateTime.add(now, 365, :day),
        fingerprint_sha256: Base.encode16(:crypto.hash(:sha256, "cert-#{unique}"), case: :lower),
        serial_number: Integer.to_string(unique),
        key_type: "RSA",
        key_size: 2048
      },
      authorize?: false,
      tenant: tenant.id
    )
  end

  # {tab, parameter, open event, modal id, fixture}
  defp modals do
    [
      {"certificates", "certificate", "view_cert_details", "#cert-details-modal",
       &tenant_certificate/1},
      {"ssl_verification", "ca_certificate", "view_ca_cert_details", "#ca-cert-details-modal",
       &ca_certificate/1}
    ]
  end

  test "a click adds the parameter, and closing goes back", %{conn: conn, tenant: tenant} do
    for {tab, param, event, modal, fixture} <- modals() do
      cert = fixture.(tenant)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}")

      view |> element(~s([phx-click="#{event}"][phx-value-id="#{cert.id}"])) |> render_click()

      assert has_element?(view, modal), tab
      assert assert_patch(view) =~ "#{param}=#{cert.id}"

      view |> element(modal) |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, modal), tab
      assert_push_event(view, "history:back", %{})
    end
  end

  test "the URL opens it; Back closes it", %{conn: conn, tenant: tenant} do
    for {tab, param, _event, modal, fixture} <- modals() do
      cert = fixture.(tenant)
      base = "/tenants/#{tenant.id}?tenants_tab=#{tab}"

      {:ok, view, _html} = live(conn, base <> "&#{param}=#{cert.id}")
      assert has_element?(view, modal), tab

      render_patch(view, base)
      refute has_element?(view, modal), tab
    end
  end

  test "leaving the tab takes the parameter out", %{conn: conn, tenant: tenant} do
    cert = tenant_certificate(tenant)

    {:ok, view, _html} =
      live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates&certificate=#{cert.id}")

    render_hook(view, "switch_tab", %{"tab" => "ssl_verification"})

    path = assert_patch(view)
    assert path =~ "tenants_tab=ssl_verification"
    refute path =~ "certificate="
  end

  test "another tenant's certificate is refused, logged and taken out", %{
    conn: conn,
    tenant: tenant
  } do
    other = create_tenant()

    for {tab, param, _event, modal, fixture} <- modals() do
      foreign = fixture.(other)

      log =
        capture_log(fn ->
          {:ok, view, _html} =
            live(conn, "/tenants/#{tenant.id}?tenants_tab=#{tab}&#{param}=#{foreign.id}")

          refute has_element?(view, modal), tab
          refute assert_patch(view) =~ "#{param}="
        end)

      assert log =~ "#{param}=#{inspect(to_string(foreign.id))}", "#{tab}: #{log}"
      assert log =~ "in this tenant", "#{tab}: #{log}"
    end
  end
end
