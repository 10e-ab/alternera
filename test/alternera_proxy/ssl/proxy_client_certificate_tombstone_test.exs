defmodule AlterneraProxy.SSL.ProxyClientCertificateTombstoneTest do
  @moduledoc """
  A deleted proxy client certificate stays unregistrable by any OTHER tenant:
  the certificate's holder is still configured with it, and registering it
  elsewhere would let that holder authenticate into (and be recorded by) a
  tenant that never issued it. "Known elsewhere" (live in another tenant, or
  tombstoned by another tenant) is ONE refusal that does not say which.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SSL.Errors.CertificateNotRegistrable
  alias AlterneraProxy.SSL.Errors.FingerprintAlreadyRegistered
  alias AlterneraProxy.SSL.ProxyClientCertificate
  alias AlterneraProxy.SSL.ProxyClientCertificateTombstone
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  setup do
    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :secure_ingress, true))

    fx = MtlsFixtures.fixtures()
    {:ok, fx: fx, a: member(), b: member()}
  end

  defp member do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, admin: admin}
  end

  defp register(%{tenant: tenant, admin: admin}, fx) do
    ProxyClientCertificate
    |> Ash.Changeset.for_create(:create, %{name: "c", cert_pem: fx.client.cert_pem},
      actor: admin,
      tenant: tenant.id
    )
    |> Ash.create()
  end

  defp destroy!(%{admin: admin}, cert) do
    cert |> Ash.Changeset.for_destroy(:destroy, %{}, actor: admin) |> Ash.destroy!()
  end

  defp refusal({:error, error}) do
    [refusal] = error.errors
    refusal
  end

  test "delete in A, register in B is refused", %{a: a, b: b, fx: fx} do
    {:ok, cert} = register(a, fx)
    destroy!(a, cert)

    assert %CertificateNotRegistrable{} = register(b, fx) |> refusal()
  end

  test "delete in A, register in A again works", %{a: a, fx: fx} do
    {:ok, cert} = register(a, fx)
    destroy!(a, cert)

    assert {:ok, again} = register(a, fx)
    assert again.fingerprint_sha256 == fx.client.fingerprint_sha256
  end

  test "live in A and tombstoned by A are refused in B with the same error and message",
       %{a: a, b: b, fx: fx} do
    {:ok, cert} = register(a, fx)
    live = register(b, fx) |> refusal()

    destroy!(a, cert)
    tombstoned = register(b, fx) |> refusal()

    assert %CertificateNotRegistrable{} = live
    assert %CertificateNotRegistrable{} = tombstoned
    assert Exception.message(live) == Exception.message(tombstoned)
    assert Exception.message(live) =~ "this certificate cannot be registered in this tenant"
    refute Exception.message(live) =~ fx.client.fingerprint_sha256
  end

  test "a never-seen certificate registers", %{a: a, fx: fx} do
    assert {:ok, _cert} = register(a, fx)
  end

  test "a duplicate inside one tenant keeps the already-registered message", %{a: a, fx: fx} do
    {:ok, _cert} = register(a, fx)

    assert %FingerprintAlreadyRegistered{} = register(a, fx) |> refusal()
  end

  test "deleting the same certificate again from another tenant takes over the tombstone",
       %{a: a, b: b, fx: fx} do
    {:ok, cert} = register(a, fx)
    destroy!(a, cert)

    # The tombstone is A's; B is refused, A may re-register and delete again.
    {:ok, again} = register(a, fx)
    destroy!(a, again)

    [tombstone] = Ash.read!(ProxyClientCertificateTombstone, authorize?: false)
    assert tombstone.fingerprint_sha256 == fx.client.fingerprint_sha256
    assert tombstone.tenant_id == a.tenant.id
    assert %CertificateNotRegistrable{} = register(b, fx) |> refusal()
  end

  test "a tenant admin can neither read nor write tombstones", %{a: a, fx: fx} do
    {:ok, cert} = register(a, fx)
    destroy!(a, cert)

    # A row exists (A just deleted a certificate) and the admin sees none of it.
    assert [_] = Ash.read!(ProxyClientCertificateTombstone, authorize?: false)
    assert {:ok, []} = Ash.read(ProxyClientCertificateTombstone, actor: a.admin)

    assert {:error, %Ash.Error.Forbidden{}} =
             ProxyClientCertificateTombstone
             |> Ash.Changeset.for_create(
               :record,
               %{fingerprint_sha256: String.duplicate("a", 64), tenant_id: a.tenant.id},
               actor: a.admin
             )
             |> Ash.create()

    assert {:ok, _} =
             ProxyClientCertificateTombstone
             |> Ash.Changeset.for_create(
               :record,
               %{fingerprint_sha256: String.duplicate("b", 64), tenant_id: a.tenant.id},
               actor: AlterneraProxy.SystemActor.new()
             )
             |> Ash.create()
  end
end
