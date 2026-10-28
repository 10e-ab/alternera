defmodule AlterneraProxyWeb.TenantShow.CertificatesTabUploadTest do
  @moduledoc """
  Upload Existing on the Certificates tab. Input that is not a certificate used
  to be stored as an uploaded CA with no validity dates (the openssl metadata
  extraction never returns an empty map), and a refused save interpolated the
  Ash error struct into the toast, which raised Protocol.UndefinedError.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Fixtures
  alias AlterneraProxy.SSL.CertificateHelper
  alias AlterneraProxy.SSL.LeafCertificateMinter
  alias AlterneraProxy.SSL.TenantCertificate

  setup do
    unique_id = System.unique_integer([:positive])
    tenant = create_tenant()

    admin =
      create_user(%{
        email: "cert-upload-admin-#{unique_id}@test.com",
        name: "Cert Upload Admin #{unique_id}",
        current_tenant_id: tenant.id
      })

    {:ok, tenant: tenant, admin: admin, unique_id: unique_id}
  end

  defp upload(view, name, pem, key_pem \\ "") do
    view |> element("button[phx-click='show_upload_cert_form']") |> render_click()

    view
    |> form("#upload-cert-form", %{
      "certificate" => %{
        "name" => name,
        "cert_pem" => pem,
        "key_pem" => key_pem,
        "description" => ""
      }
    })
    |> render_submit()
  end

  defp generated_ca do
    {:ok, ca} = CertificateHelper.generate_ca_certificate(%{organization: "Upload Test"})
    ca
  end

  defp with_passphrase(key_pem) do
    path = Path.join(System.tmp_dir!(), "ca-upload-#{System.unique_integer([:positive])}.pem")
    File.write!(path, key_pem)

    {encrypted, 0} =
      System.cmd("openssl", ["pkcs8", "-topk8", "-in", path, "-passout", "pass:test-passphrase"])

    File.rm!(path)
    encrypted
  end

  defp certificates(tenant),
    do: Ash.read!(TenantCertificate, tenant: tenant.id, authorize?: false)

  test "input that is not a certificate is refused and nothing is stored", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates")

    upload(view, "Garbage #{unique_id}", Fixtures.invalid_pem())

    assert_push_event(view, "notification", %{
      type: "error",
      message: "Failed to upload certificate: Invalid certificate format"
    })

    assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
  end

  test "a refused save renders the reason instead of crashing", %{
    conn: conn,
    tenant: tenant,
    admin: admin
  } do
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates")

    upload(view, String.duplicate("n", 256), Fixtures.test_ca_cert_pem())

    assert_push_event(view, "notification", %{type: "error", message: message})
    assert message =~ "Failed to upload certificate: name:"
    assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
    assert render(view) =~ "Upload Existing"
  end

  test "a valid CA uploads with its derived metadata", %{
    conn: conn,
    tenant: tenant,
    admin: admin,
    unique_id: unique_id
  } do
    name = "Uploaded CA #{unique_id}"
    conn = log_in_user(conn, admin)
    {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates")

    upload(view, name, Fixtures.test_ca_cert_pem())

    assert [cert] = Enum.filter(certificates(tenant), &(&1.name == name))
    assert cert.cert_type == :uploaded
    assert %DateTime{} = cert.valid_until
    assert is_binary(cert.fingerprint) and cert.fingerprint != ""
    assert is_binary(cert.common_name) and cert.common_name != ""
  end

  describe "the private key" do
    setup %{conn: conn, tenant: tenant, admin: admin} do
      conn = log_in_user(conn, admin)
      {:ok, view, _html} = live(conn, "/tenants/#{tenant.id}?tenants_tab=certificates")
      %{view: view, ca: generated_ca()}
    end

    test "a CA uploads with its own key", %{view: view, ca: ca, tenant: tenant} do
      upload(view, "With key", ca.cert_pem, ca.key_pem)

      assert [cert] = Enum.filter(certificates(tenant), &(&1.name == "With key"))
      assert is_binary(cert.ca_key_pem_encrypted)
    end

    # openssl asks for a passphrase when it signs with such a key, and waits.
    @tag :capture_log
    test "a passphrase-protected key is refused", %{view: view, ca: ca, tenant: tenant} do
      upload(view, "Locked", ca.cert_pem, with_passphrase(ca.key_pem))

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "passphrase"
      assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
    end

    @tag :capture_log
    test "a key that is not the certificate's is refused", %{view: view, ca: ca, tenant: tenant} do
      upload(view, "Mismatch", ca.cert_pem, generated_ca().key_pem)

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "does not match"
      assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
    end

    @tag :capture_log
    test "a key that is not a private key is refused", %{view: view, ca: ca, tenant: tenant} do
      upload(view, "Not a key", ca.cert_pem, ca.cert_pem)

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "not a PEM-encoded"
      assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
    end

    @tag :capture_log
    test "a certificate that is not a CA is refused", %{view: view, ca: ca, tenant: tenant} do
      {:ok, leaf} = LeafCertificateMinter.mint(["leaf.example.com"], ca.cert_pem, ca.key_pem)

      upload(view, "Leaf", leaf.cert_pem, leaf.key_pem)

      assert_push_event(view, "notification", %{type: "error", message: message})
      assert message =~ "not a CA"
      assert Enum.filter(certificates(tenant), &(&1.cert_type == :uploaded)) == []
    end
  end
end
