defmodule AlterneraProxy.SSL.UpstreamCaCertificatePinnedHostTest do
  @moduledoc """
  `pinned_host` binds a pinned upstream certificate to the host it was saved
  for. It is stored normalised, and the rows the UI saved before the column
  existed are given a host by SQL shared with the migration.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Fixtures
  alias AlterneraProxy.Repo
  alias AlterneraProxy.SSL.CertificateExtractor
  alias AlterneraProxy.SSL.UpstreamCaCertificate
  alias AlterneraProxy.SSL.UpstreamCaPinnedHostBackfill
  alias AlterneraProxy.TestHelpers

  setup do
    %{tenant: TestHelpers.create_tenant()}
  end

  defp attrs(tenant, extra) do
    pem = Fixtures.test_ca_cert_pem()
    {:ok, info} = CertificateExtractor.extract_from_pem(pem)

    Map.merge(
      %{
        tenant_id: tenant.id,
        name: "Pinned #{System.unique_integer([:positive])}",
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
      extra
    )
  end

  defp create_cert(tenant, extra \\ %{}) do
    UpstreamCaCertificate
    |> Ash.Changeset.for_create(:create, attrs(tenant, extra),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create()
  end

  describe "create" do
    test "stores the host trimmed, lowercased and without a trailing dot", %{tenant: tenant} do
      assert {:ok, cert} = create_cert(tenant, %{pinned_host: "  App.Internal.Example. "})
      assert cert.pinned_host == "app.internal.example"
    end

    test "stores nil when none is given", %{tenant: tenant} do
      assert {:ok, cert} = create_cert(tenant)
      assert cert.pinned_host == nil
    end

    test "stores nil for an empty string", %{tenant: tenant} do
      assert {:ok, cert} = create_cert(tenant, %{pinned_host: ""})
      assert cert.pinned_host == nil
    end

    test "refuses a value over 255 bytes", %{tenant: tenant} do
      assert {:error, _} = create_cert(tenant, %{pinned_host: String.duplicate("a", 256)})
    end
  end

  describe "backfill SQL" do
    defp insert_row(tenant, name, description) do
      id = Ecto.UUID.generate()
      {:ok, tenant_id} = Ecto.UUID.dump(tenant.id)
      {:ok, id_bin} = Ecto.UUID.dump(id)
      pem = Fixtures.test_ca_cert_pem()

      Repo.query!(
        """
        INSERT INTO upstream_ca_certificates
          (id, tenant_id, name, description, cert_pem, subject, issuer, valid_from,
           valid_until, fingerprint_sha256, serial_number, key_type, key_size,
           inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, $5, 's', 'i', now(), now(), $6, '1', 'RSA', 2048, now(), now())
        """,
        [id_bin, tenant_id, name, description, pem, id]
      )

      id_bin
    end

    defp pinned_host(id_bin) do
      %{rows: [[host]]} =
        Repo.query!("SELECT pinned_host FROM upstream_ca_certificates WHERE id = $1", [id_bin])

      host
    end

    test "sets the host of UI-saved rows and leaves every other row alone", %{tenant: tenant} do
      extracted = insert_row(tenant, "Anything", "Extracted from App.Example.COM:8443")
      ipv4 = insert_row(tenant, "Anything", "Extracted from 10.0.0.5:443")
      imported = insert_row(tenant, "Api.Example.com CA Certificate", "Imported from SSL error")
      upload = insert_row(tenant, "Corp Root", "uploaded by hand")
      near_miss = insert_row(tenant, "Anything", "Extracted from a b:443")
      wrong_name = insert_row(tenant, "Corp Root", "Imported from SSL error")

      Enum.each(UpstreamCaPinnedHostBackfill.statements(), &Repo.query!/1)

      assert pinned_host(extracted) == "app.example.com"
      assert pinned_host(ipv4) == "10.0.0.5"
      assert pinned_host(imported) == "api.example.com"
      assert pinned_host(upload) == nil
      assert pinned_host(near_miss) == nil
      assert pinned_host(wrong_name) == nil
    end
  end
end
