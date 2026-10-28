defmodule AlterneraProxy.SSL.TenantCaBackfillTest do
  @moduledoc """
  Verifies the existing-tenant CA backfill: it provisions an INACTIVE default
  CA for tenants that have none, skips tenants that already have any cert, and
  can optionally activate.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.SSL.TenantCaBackfill
  alias AlterneraProxy.SSL.TenantCertificate

  defp system, do: AlterneraProxy.SystemActor.new()

  defp certs_for(tenant_id) do
    {:ok, certs} = Ash.read(TenantCertificate, actor: system(), tenant: tenant_id)
    certs
  end

  setup do
    t1 = AlterneraProxy.Fixtures.create_test_tenant()
    t2 = AlterneraProxy.Fixtures.create_test_tenant()
    with_cert = AlterneraProxy.Fixtures.create_test_tenant()

    # Give `with_cert` a pre-existing (cheap, no-openssl) cert so backfill skips it.
    {:ok, _} =
      TenantCertificate.create(
        %{tenant_id: with_cert.id, name: "Existing", cert_type: :uploaded},
        actor: system(),
        tenant: with_cert.id
      )

    on_exit(fn ->
      for t <- [t1, t2, with_cert], do: File.rm_rf(Path.join("priv/ssl/tenants", t.id))
    end)

    %{t1: t1, t2: t2, with_cert: with_cert}
  end

  test "provisions inactive CAs for tenants with none, skips tenants that already have one", %{
    t1: t1,
    t2: t2,
    with_cert: with_cert
  } do
    summary = TenantCaBackfill.run(tenant_ids: [t1.id, t2.id, with_cert.id])

    assert summary == %{provisioned: 2, skipped: 1, failed: 0}

    for t <- [t1, t2] do
      certs = certs_for(t.id)
      assert [cert] = certs
      assert cert.cert_type == :generated
      # CRITICAL: backfilled CAs must be INACTIVE (no signing-behaviour change).
      refute cert.active
      assert cert.ca_cert_pem =~ "BEGIN CERTIFICATE"
    end

    # The pre-existing tenant is untouched (still exactly its one original cert).
    assert [only] = certs_for(with_cert.id)
    assert only.name == "Existing"
  end

  test "activate: true makes the backfilled CA active", %{t1: t1} do
    summary = TenantCaBackfill.run(tenant_ids: [t1.id], activate: true)

    assert summary == %{provisioned: 1, skipped: 0, failed: 0}

    assert {:ok, active} =
             TenantCertificate.get_active_for_tenant(%{tenant_id: t1.id},
               actor: system(),
               tenant: t1.id
             )

    assert active.cert_type == :generated
    assert active.active
  end
end
