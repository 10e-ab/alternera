defmodule AlterneraProxy.Mcp.UpstreamCaCertificateToolsTest do
  @moduledoc """
  The MCP `create_upstream_ca_cert` tool passed only the name, description and
  PEM to a resource whose subject, validity and fingerprint attributes are
  required and derived by nobody, so it could never create anything. It now
  derives them from the PEM the way the SSL Verification tab does.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Fixtures
  alias AlterneraProxy.Mcp.CertificateTools
  alias AlterneraProxy.SSL.UpstreamCaCertificate
  alias AlterneraProxy.TestHelpers

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role \\ :tenant_admin) do
    CertificateTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  test "creates the certificate with its derived metadata", %{tenant: tenant} do
    assert {:ok, cert} =
             run(
               :create_upstream_ca_cert,
               %{
                 name: "Corp Root",
                 description: "via MCP",
                 cert_pem: Fixtures.test_ca_cert_pem()
               },
               tenant
             )

    assert cert.name == "Corp Root"
    assert is_binary(cert.fingerprint_sha256) and cert.fingerprint_sha256 != ""
    assert is_binary(cert.subject) and cert.subject != ""
    assert %DateTime{} = cert.valid_until

    assert [%UpstreamCaCertificate{name: "Corp Root"}] =
             Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false)
  end

  test "refuses input that is not a certificate", %{tenant: tenant} do
    assert {:error, error} =
             run(
               :create_upstream_ca_cert,
               %{name: "Garbage", cert_pem: Fixtures.invalid_pem()},
               tenant
             )

    assert Exception.message(error) =~ "Failed to create: No certificate found in PEM data"
    assert Ash.read!(UpstreamCaCertificate, tenant: tenant.id, authorize?: false) == []
  end

  test "stores a normalised pinned_host and returns it from create and list", %{tenant: tenant} do
    assert {:ok, cert} =
             run(
               :create_upstream_ca_cert,
               %{
                 name: "Pinned",
                 cert_pem: Fixtures.test_ca_cert_pem(),
                 pinned_host: " App.Example.com. "
               },
               tenant
             )

    assert cert.pinned_host == "app.example.com"

    assert {:ok, %{upstream_ca_certificates: [listed]}} =
             run(:list_upstream_ca_certs, %{}, tenant)

    assert listed.pinned_host == "app.example.com"
  end

  test "pinned_host is nil when the argument is omitted", %{tenant: tenant} do
    assert {:ok, cert} =
             run(
               :create_upstream_ca_cert,
               %{name: "Plain", cert_pem: Fixtures.test_ca_cert_pem()},
               tenant
             )

    assert cert.pinned_host == nil
  end
end
