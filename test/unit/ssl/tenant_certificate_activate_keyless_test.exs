defmodule AlterneraProxy.SSL.TenantCertificateActivateKeylessTest do
  @moduledoc """
  A CA uploaded without its private key cannot sign leaf certificates, yet it
  could be activated: the banner and notification cleared while every CONNECT
  fell back to passthrough. `:activate` now refuses it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Fixtures
  alias AlterneraProxy.SSL.CertificateHelper
  alias AlterneraProxy.SSL.TenantCertificate
  alias AlterneraProxy.TestHelpers

  defp system, do: AlterneraProxy.SystemActor.new()

  defp create!(tenant, attrs) do
    {:ok, cert} =
      TenantCertificate.create(Map.put(attrs, :tenant_id, tenant.id),
        actor: system(),
        tenant: tenant.id
      )

    cert
  end

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  test "an uploaded CA without a private key cannot be activated", %{tenant: tenant} do
    cert =
      create!(tenant, %{
        name: "Key-less",
        cert_type: :uploaded,
        ca_cert_pem: Fixtures.test_ca_cert_pem()
      })

    assert {:error, error} = TenantCertificate.activate(cert, actor: system())
    assert ErrorMessage.human(error) =~ "uploaded without its private key"
    refute Ash.get!(TenantCertificate, cert.id, tenant: tenant.id, authorize?: false).active
  end

  test "an uploaded CA with its key still activates", %{tenant: tenant} do
    encrypted = CertificateHelper.encrypt_private_key("not a real key", tenant.id)

    cert =
      create!(tenant, %{
        name: "With key",
        cert_type: :uploaded,
        ca_cert_pem: Fixtures.test_ca_cert_pem(),
        ca_key_pem_encrypted: encrypted
      })

    assert {:ok, %{active: true}} = TenantCertificate.activate(cert, actor: system())
  end
end
