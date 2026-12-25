defmodule AlterneraWeb.TenantShow.SslVerificationExtractTest do
  @moduledoc """
  Extract from Host on the SSL Verification tab, end to end against a local
  TLS listener. Save Certificate used to raise a KeyError: the tab read
  `cert_pem` from the extracted map while the extractor returns it as `pem`.

  Extracting makes the proxy host open a connection to a host and port the
  user names, and what comes back is only of use to someone who may save an
  upstream CA certificate, so it needs the tenant admin role: without it the
  form is not rendered, and the event is refused before anything is dialled.
  A `log_viewer` cannot open `/tenants/:id` at all, so the refusal is driven
  here by a member whose role changes while the page is open, and the
  missing form by rendering the tab the way the page would for such a user.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.ReverseProxyTestHelpers
  alias Alternera.SSL.UpstreamCaCertificate
  alias AlterneraWeb.TenantShow.SslVerificationTab

  @extract_form "form[phx-submit='extract_certificate_from_host']"

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "ssl-extract-admin-#{unique_id}@test.com",
        name: "SSL Extract Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    cert = ReverseProxyTestHelpers.generate_self_signed_cert("localhost")
    dir = Path.join(System.tmp_dir!(), "alternera_ssl_extract_#{unique_id}")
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

    {:ok,
     tenant: tenant,
     admin: admin,
     unique_id: unique_id,
     port: port,
     fingerprint: cert.fingerprint_sha256}
  end

  # Every connection that reaches the listener is reported to the test, so a
  # test can tell a dial that failed from a dial that was never made.
  defp accept_loop(lsock, test_pid) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
         _ = send(test_pid, :tls_connection_accepted),
         {:ok, ssock} <- :ssl.handshake(tsock, 5_000) do
      # Hold the connection open and let the client hang up. The extractor
      # reads the peer certificate AFTER :ssl.connect/4 has returned, so
      # closing here races that read: once the client's connection process
      # handles our close_notify it terminates, and :ssl.peercert/1 then
      # answers {:error, :closed}. Five milliseconds of scheduling delay on
      # the client loses that race every time, which is what CI produced.
      _ = :ssl.recv(ssock, 0, 5_000)
      :ssl.close(ssock)
    end

    accept_loop(lsock, test_pid)
  end

  test "an extracted certificate can be reviewed and saved", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id,
    port: port,
    fingerprint: fingerprint
  } do
    name = "Extracted #{unique_id}"
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

    view
    |> form(@extract_form, %{
      "extract" => %{"host" => "localhost", "port" => Integer.to_string(port)}
    })
    |> render_submit()

    assert_receive :tls_connection_accepted
    assert has_element?(view, "#extracted-cert-form")
    assert render(view) =~ "Extracted from localhost:#{port}"

    view
    |> form("#extracted-cert-form", %{"name" => name, "description" => "saved in a test"})
    |> render_submit()

    assert [cert] =
             Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)
             |> Enum.filter(&(&1.name == name))

    assert cert.fingerprint_sha256 == fingerprint
    assert cert.cert_pem =~ "BEGIN CERTIFICATE"
    # The host's own certificate is trusted for that host only.
    assert cert.pinned_host == "localhost"
    refute has_element?(view, "#extracted-cert-form")
  end

  test "a member demoted while the page is open is sent away before anything is dialled", %{
    conn: conn,
    tenant: tenant,
    admin: admin
  } do
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

    MaskingFixtures.set_role(admin, tenant, "log_viewer")

    # The demotion reloads the open page (`Changes.BroadcastAccessChanged`),
    # and the reloaded page is not offered to a log_viewer at all.
    assert_redirect(view, "/")
    refute_receive :tls_connection_accepted, 200
  end

  # A developer writes pipelines, not the tenant's trust: the event asks for
  # tenant admin. The role changes without the reload a real demotion
  # sends, which is the moment the handler's own check is for.
  test "a tenant admin made a developer while the page is open cannot extract", %{
    conn: conn,
    tenant: tenant,
    port: port
  } do
    member = MaskingFixtures.member(tenant, "tenant_admin")
    conn = log_in_user(conn, member)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=ssl_verification")

    MaskingFixtures.set_role_unannounced(member, tenant, "developer")

    view
    |> form(@extract_form, %{
      "extract" => %{"host" => "localhost", "port" => Integer.to_string(port)}
    })
    |> render_submit()

    refute_receive :tls_connection_accepted, 200
    refute has_element?(view, "#extracted-cert-form")
    assert render(view) =~ "You don&#39;t have permission to extract a certificate from a host"
    assert [] = Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)
  end

  test "the extract form is not rendered for a user who may not manage the tenant", %{
    tenant: tenant
  } do
    viewer = MaskingFixtures.member(tenant, "log_viewer")

    html =
      render_component(SslVerificationTab,
        id: "ssl-verification-tab",
        tenant: tenant,
        current_user: viewer,
        can_manage_tenant_data: false
      )

    document = LazyHTML.from_fragment(html)

    assert Enum.empty?(LazyHTML.query(document, @extract_form))
    assert Enum.empty?(LazyHTML.query(document, "#ca-cert-extract-toggle-ssl-verification-tab"))

    # Uploading a PEM dials nothing and is refused by the resource policy,
    # so its form is not part of this.
    refute Enum.empty?(LazyHTML.query(document, "form[phx-submit='upload_ca_certificate']"))
  end
end
