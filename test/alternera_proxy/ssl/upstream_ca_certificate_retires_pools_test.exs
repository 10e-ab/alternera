defmodule AlterneraProxy.SSL.UpstreamCaCertificateRetiresPoolsTest do
  @moduledoc """
  A pooled upstream connection was verified under the trust in force when it
  was dialled, so deleting an upstream CA retires the tenant's pools.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Fixtures
  alias AlterneraProxy.Proxy.PoolManager
  alias AlterneraProxy.SSL.CertificateExtractor
  alias AlterneraProxy.SSL.UpstreamCaCertificate
  alias AlterneraProxy.TestHelpers

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  defp create_ca(tenant) do
    pem = Fixtures.test_ca_cert_pem()
    {:ok, info} = CertificateExtractor.extract_from_pem(pem)

    UpstreamCaCertificate
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "CA #{System.unique_integer([:positive])}",
        cert_pem: pem,
        subject: info.subject,
        issuer: info.issuer,
        valid_from: info.valid_from,
        valid_until: info.valid_until,
        serial_number: info.serial_number,
        fingerprint_sha256: info.fingerprint_sha256,
        key_type: info.key_type,
        key_size: info.key_size
      },
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!()
  end

  test "destroying a CA retires the tenant's pools", %{tenant: tenant} do
    ca = create_ca(tenant)
    assert PoolManager.generation(tenant.id) == 0

    ca
    |> Ash.Changeset.for_destroy(:destroy, %{}, authorize?: false, tenant: tenant.id)
    |> Ash.destroy!()

    assert PoolManager.generation(tenant.id) == 1
  end

  test "creating a CA leaves the pools alone", %{tenant: tenant} do
    create_ca(tenant)
    assert PoolManager.generation(tenant.id) == 0
  end

  test "renaming a CA leaves the pools alone", %{tenant: tenant} do
    ca = create_ca(tenant)

    ca
    |> Ash.Changeset.for_update(:update, %{name: "Renamed", description: "d"},
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.update!()

    assert PoolManager.generation(tenant.id) == 0
  end
end
