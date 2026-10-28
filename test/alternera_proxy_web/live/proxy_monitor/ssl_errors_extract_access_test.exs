defmodule AlterneraProxyWeb.ProxyMonitor.SslErrorsExtractAccessTest do
  @moduledoc """
  **Extract Cert from Host** on an expanded SSL-error row makes the proxy
  host open a connection to the row's host and port, then saves what it
  finds as an upstream CA certificate. Saving needs the tenant admin role,
  so the dial does too: any other member gets the row's menu without that
  item, and the event is refused before anything is dialled.

  Runs against a local TLS listener that reports every connection it
  accepts, which is what tells a refused dial from a failed one.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Proxy.CertificateError
  alias AlterneraProxy.ReverseProxyTestHelpers
  alias AlterneraProxy.SSL.UpstreamCaCertificate

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    cert = ReverseProxyTestHelpers.generate_self_signed_cert("localhost")
    dir = Path.join(System.tmp_dir!(), "alternera_ssl_errors_extract_#{unique_id}")
    File.mkdir_p!(dir)
    certfile = Path.join(dir, "cert.pem")
    keyfile = Path.join(dir, "key.pem")
    File.write!(certfile, cert.cert_pem)
    File.write!(keyfile, cert.key_pem)

    {:ok, lsock} =
      :ssl.listen(0,
        certfile: certfile,
        keyfile: keyfile,
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(lsock)
    test_pid = self()
    acceptor = spawn(fn -> accept_loop(lsock, test_pid) end)

    on_exit(fn ->
      :ssl.close(lsock)
      Process.exit(acceptor, :kill)
      File.rm_rf(dir)
    end)

    error =
      CertificateError
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        host: "localhost",
        port: port,
        error_direction: :upstream,
        error_type: :self_signed,
        error_message: "self signed certificate",
        occurred_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, port: port, error: error}
  end

  defp accept_loop(lsock, test_pid) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
         _ = send(test_pid, :tls_connection_accepted),
         {:ok, ssock} <- :ssl.handshake(tsock, 5_000) do
      # Hold the connection open and let the client hang up: closing here
      # races the extractor's read of the peer certificate.
      _ = :ssl.recv(ssock, 0, 5_000)
      :ssl.close(ssock)
    end

    accept_loop(lsock, test_pid)
  end

  defp open_expanded_row(conn, user, error) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), "/monitor?monitor_tab=ssl_errors&time_range=60")

    render_async(view, 5_000)

    row = "#ssl-errors-tab [data-row-id='#{error.id}']"
    assert_eventually(fn -> assert has_element?(view, row) end)

    view |> element(row <> " .main-row-content") |> render_click()
    assert has_element?(view, "#cert-error-details-#{error.id}")
    view
  end

  defp extract_button(error),
    do: "#cert-error-details-#{error.id} button[phx-click='extract_certificate']"

  defp certificates(tenant),
    do: Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)

  for role <- ["log_viewer", "test_admin"] do
    describe "a #{role}" do
      test "gets the row's menu without Extract Cert from Host", ctx do
        user = MaskingFixtures.member(ctx.tenant, unquote(role))
        view = open_expanded_row(ctx.conn, user, ctx.error)

        assert has_element?(view, "#actions-button-#{ctx.error.id}")
        refute has_element?(view, extract_button(ctx.error))
      end

      test "is refused before anything is dialled when the event is pushed anyway", ctx do
        user = MaskingFixtures.member(ctx.tenant, unquote(role))
        view = open_expanded_row(ctx.conn, user, ctx.error)

        view
        |> with_target("#ssl-errors-tab")
        |> render_click("extract_certificate", %{
          "host" => "localhost",
          "port" => Integer.to_string(ctx.port),
          "error-id" => ctx.error.id
        })

        assert_push_event(view, "notification", %{
          type: "error",
          message: "You don't have permission to extract a certificate from a host"
        })

        refute_receive :tls_connection_accepted, 200
        assert certificates(ctx.tenant) == []
        assert has_element?(view, "#ssl-errors-tab [data-row-id='#{ctx.error.id}']")
      end
    end
  end

  describe "a tenant admin" do
    test "gets Extract Cert from Host in the row's menu, and it dials the host", ctx do
      user = MaskingFixtures.member(ctx.tenant, "tenant_admin")
      view = open_expanded_row(ctx.conn, user, ctx.error)

      view |> element(extract_button(ctx.error)) |> render_click()

      assert_receive :tls_connection_accepted
    end
  end
end
