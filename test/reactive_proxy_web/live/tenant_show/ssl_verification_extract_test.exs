defmodule ReactiveProxyWeb.TenantShow.SslVerificationExtractTest do
  @moduledoc """
  Extract from Host on the SSL Verification tab, end to end against a local
  TLS listener. Save Certificate used to raise a KeyError: the tab read
  `cert_pem` from the extracted map while the extractor returns it as `pem`.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.ReverseProxyTestHelpers
  alias ReactiveProxy.SSL.UpstreamCaCertificate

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
    dir = Path.join(System.tmp_dir!(), "rp_ssl_extract_#{unique_id}")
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
    acceptor = spawn(fn -> accept_loop(lsock) end)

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

  defp accept_loop(lsock) do
    with {:ok, tsock} <- :ssl.transport_accept(lsock),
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

    accept_loop(lsock)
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
    |> form("form[phx-submit='extract_certificate_from_host']", %{
      "extract" => %{"host" => "localhost", "port" => Integer.to_string(port)}
    })
    |> render_submit()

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
    refute has_element?(view, "#extracted-cert-form")
  end
end
