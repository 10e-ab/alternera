defmodule AlterneraProxyWeb.ProxyMonitor.SslErrorsCertificateSaveTest do
  @moduledoc """
  The two SSL-errors remedies that trust an upstream certificate — "Extract
  Cert from Host" and "Import Certificate" — save an `UpstreamCaCertificate`
  for the current tenant and then remove the error row.

  `UpstreamCaCertificate` uses attribute multitenancy, so the create has to
  carry the tenant; without it both remedies failed with "Failed to import
  certificate" and nothing was saved.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Proxy.CertificateError
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.UpstreamCaCertificate

  setup do
    tenant = create_tenant()
    user = MaskingFixtures.member(tenant, "tenant_admin")
    cert = ReverseProxyTestHelpers.generate_self_signed_cert("localhost")
    port = start_tls_listener(cert)

    {:ok, tenant: tenant, user: user, cert: cert, port: port}
  end

  defp start_tls_listener(cert) do
    test_pid = self()

    {:ok, listen} =
      :ssl.listen(0,
        certs_keys: [%{cert: cert.cert_der, key: decode_key(cert.key_pem)}],
        reuseaddr: true,
        active: false,
        mode: :binary
      )

    {:ok, {_addr, port}} = :ssl.sockname(listen)

    acceptor =
      spawn_link(fn -> accept_loop(listen, test_pid) end)

    on_exit(fn ->
      Process.exit(acceptor, :kill)
      :ssl.close(listen)
    end)

    port
  end

  defp accept_loop(listen, test_pid) do
    case :ssl.transport_accept(listen) do
      {:ok, tsock} ->
        case :ssl.handshake(tsock, 5_000) do
          {:ok, ssock} ->
            send(test_pid, :tls_connection_accepted)
            # Hold the connection open until the client goes away.
            _ = :ssl.recv(ssock, 0, 5_000)
            :ssl.close(ssock)

          {:error, _reason} ->
            :ok
        end

        accept_loop(listen, test_pid)

      {:error, _reason} ->
        :ok
    end
  end

  defp decode_key(key_pem) do
    [entry] = :public_key.pem_decode(key_pem)

    case entry do
      {:ECPrivateKey, der, :not_encrypted} -> {:ECPrivateKey, der}
      {:RSAPrivateKey, der, :not_encrypted} -> {:RSAPrivateKey, der}
      {:PrivateKeyInfo, der, :not_encrypted} -> {:PrivateKeyInfo, der}
    end
  end

  defp create_error(tenant, port, attrs \\ %{}) do
    CertificateError
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          host: "localhost",
          port: port,
          error_direction: :upstream,
          error_type: :self_signed,
          error_message: "self signed certificate",
          occurred_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp open_expanded_row(conn, user, error) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), "/monitor?monitor_tab=ssl_errors&time_range=60")

    render_async(view, 5_000)

    row = "#ssl-errors-tab [data-row-id='#{error.id}']"

    assert_eventually(fn -> assert has_element?(view, row) end)

    view |> element(row <> " .main-row-content") |> render_click()

    assert has_element?(view, "#cert-error-details-#{error.id}")

    {view, row}
  end

  defp saved_certificates(tenant) do
    Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)
  end

  defp error_exists?(tenant, error) do
    case Ash.get(CertificateError, error.id, tenant: tenant.id, authorize?: false) do
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  describe "Extract Cert from Host" do
    test "saves the host's certificate for the tenant and removes the error", %{
      conn: conn,
      tenant: tenant,
      user: user,
      cert: cert,
      port: port
    } do
      error = create_error(tenant, port)
      {view, row} = open_expanded_row(conn, user, error)

      view
      |> element("#cert-error-details-#{error.id} button[phx-click='extract_certificate']")
      |> render_click()

      assert_receive :tls_connection_accepted, 5_000

      assert [saved] = saved_certificates(tenant)
      assert saved.tenant_id == tenant.id
      assert saved.fingerprint_sha256 == cert.fingerprint_sha256
      assert saved.description == "Extracted from localhost:#{port}"

      assert_push_event(view, "notification", %{
        type: "success",
        message: "Certificate extracted and imported for localhost"
      })

      refute error_exists?(tenant, error)
      assert_eventually(fn -> refute has_element?(view, row) end)
    end
  end

  describe "Import Certificate" do
    test "saves the recorded server certificate for the tenant and removes the error", %{
      conn: conn,
      tenant: tenant,
      user: user,
      cert: cert,
      port: port
    } do
      error = create_error(tenant, port, %{server_certificate_pem: cert.cert_pem})
      {view, row} = open_expanded_row(conn, user, error)

      view
      |> element("#cert-error-details-#{error.id} button[phx-click='import_certificate']")
      |> render_click()

      assert [saved] = saved_certificates(tenant)
      assert saved.tenant_id == tenant.id
      # Ash trims `:string` attributes, so the stored PEM loses its final newline.
      assert saved.cert_pem == String.trim(cert.cert_pem)
      assert saved.fingerprint_sha256 == cert.fingerprint_sha256

      assert_push_event(view, "notification", %{
        type: "success",
        message: "Certificate imported successfully for localhost"
      })

      refute error_exists?(tenant, error)
      assert_eventually(fn -> refute has_element?(view, row) end)
    end
  end
end
