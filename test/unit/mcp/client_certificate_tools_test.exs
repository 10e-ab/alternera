defmodule ReactiveProxy.Mcp.ClientCertificateToolsTest do
  @moduledoc """
  T017 — MCP contract test for the five upstream client certificate tools
  (specs/028-upstream-mtls-client/contracts/client_certificates_api.md):

    * `list_upstream_client_certs`   → `%{upstream_client_certificates: [metadata…]}`
    * `create_upstream_client_cert`  → created metadata; errors per the
      create-error table (distinct codes, key material never reflected)
    * `delete_upstream_client_cert`  → `%{deleted: true}`
    * `activate_upstream_client_cert` / `deactivate_upstream_client_cert`
      → updated metadata

  MCP tools are plain Ash generic actions authorized by
  `ReactiveProxy.Checks.ApiKeyRole` (actor-metadata role check), so a
  lightweight plain-map actor is sufficient — same approach as
  `ReactiveProxy.Mcp.ReverseProxyToolsTest`. Reads allow
  tenant_admin/test_admin/log_viewer; writes are tenant_admin only
  (mirrors the upstream-CA tool policies).

  Written TDD-first: fails until T019 adds the actions to
  `ReactiveProxy.Mcp.CertificateTools`.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Mcp.CertificateTools
  alias ReactiveProxy.SSL.UpstreamClientCertificate
  alias ReactiveProxy.Test.MtlsFixtures
  alias ReactiveProxy.TestHelpers

  @metadata_fields [
    :id,
    :name,
    :description,
    :subject,
    :fingerprint_sha256,
    :serial_number,
    :key_type,
    :host_patterns,
    :active,
    :valid_from,
    :valid_until,
    :inserted_at,
    :updated_at
  ]

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()
    {:ok, fx: fx, tenant: tenant}
  end

  defp actor(role), do: %{__metadata__: %{api_key: %{role: role}}}

  defp run(action, args, tenant, role) do
    CertificateTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp valid_args(fx, overrides \\ %{}) do
    Map.merge(
      %{
        name: "mcp-mule-ingest",
        cert_pem: fx.client.cert_pem,
        chain_pem: fx.client.chain_pem,
        key_pem: fx.client.key_pem_plain,
        host_patterns: ["eu1.ingest.mulesoft.com", "*.ingest.mulesoft.com"]
      },
      overrides
    )
  end

  # Direct-to-resource creation for tests exercising list/delete/activate —
  # keeps them independent of the create tool.
  defp create_cert!(tenant, fx, overrides \\ %{}) do
    params = valid_args(fx, overrides)

    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, params, tenant: tenant.id, authorize?: false)
    |> Ash.create!()
  end

  defp refute_key_material(cert_map) when is_map(cert_map) do
    refute Map.has_key?(cert_map, :key_pem)
    refute Map.has_key?(cert_map, :key_pem_encrypted)
    refute Map.has_key?(cert_map, :key_password)

    refute inspect(cert_map, limit: :infinity, printable_limit: :infinity) =~ "PRIVATE KEY"
  end

  # The whole error rendered as text, however the tool chose to wrap it —
  # the contract cares about WHAT is (and isn't) in there, not the shape.
  defp error_text(error) do
    message =
      if is_exception(error) do
        Exception.message(error)
      else
        ""
      end

    message <> " " <> inspect(error, limit: :infinity, printable_limit: :infinity)
  end

  defp assert_create_error(args, tenant, code_regex) do
    assert {:error, error} = run(:create_upstream_client_cert, args, tenant, :tenant_admin)

    text = error_text(error)
    assert text =~ code_regex, "expected error matching #{inspect(code_regex)} in: #{text}"

    # Key material and passwords are never reflected in errors.
    refute text =~ "PRIVATE KEY"

    error
  end

  describe "list_upstream_client_certs" do
    test "returns metadata for the tenant's certificates", %{tenant: tenant, fx: fx} do
      _a = create_cert!(tenant, fx, %{name: "cert-a"})
      _b = create_cert!(tenant, fx, %{name: "cert-b", host_patterns: ["b.example.com"]})

      assert {:ok, %{upstream_client_certificates: certs}} =
               run(:list_upstream_client_certs, %{}, tenant, :tenant_admin)

      assert length(certs) == 2
      assert Enum.sort(Enum.map(certs, & &1.name)) == ["cert-a", "cert-b"]

      for cert <- certs do
        for field <- @metadata_fields do
          assert Map.has_key?(cert, field),
                 "expected #{inspect(field)} in list entry: #{inspect(Map.keys(cert))}"
        end

        refute_key_material(cert)
      end
    end

    test "readable by every authenticated role", %{tenant: tenant, fx: fx} do
      _cert = create_cert!(tenant, fx)

      for role <- [:tenant_admin, :test_admin, :log_viewer] do
        assert {:ok, %{upstream_client_certificates: [_]}} =
                 run(:list_upstream_client_certs, %{}, tenant, role)
      end
    end

    test "does not see another tenant's certificates", %{tenant: tenant, fx: fx} do
      _cert = create_cert!(tenant, fx)
      other_tenant = TestHelpers.create_tenant()

      assert {:ok, %{upstream_client_certificates: []}} =
               run(:list_upstream_client_certs, %{}, other_tenant, :tenant_admin)
    end
  end

  describe "create_upstream_client_cert — happy paths" do
    test "plaintext key: returns derived metadata only, persists the cert", %{
      tenant: tenant,
      fx: fx
    } do
      assert {:ok, result} =
               run(:create_upstream_client_cert, valid_args(fx), tenant, :tenant_admin)

      assert result.name == "mcp-mule-ingest"
      assert result.fingerprint_sha256 == fx.client.fingerprint_sha256
      assert result.key_type =~ ~r/rsa/i
      assert result.active == true
      assert result.host_patterns == ["eu1.ingest.mulesoft.com", "*.ingest.mulesoft.com"]
      assert %DateTime{} = result.valid_from
      assert %DateTime{} = result.valid_until

      refute_key_material(result)

      assert {:ok, _cert} =
               Ash.get(UpstreamClientCertificate, result.id, tenant: tenant.id, authorize?: false)
    end

    test "encrypted key + password", %{tenant: tenant, fx: fx} do
      args =
        valid_args(fx, %{
          key_pem: fx.client.key_pem_traditional_encrypted,
          key_password: MtlsFixtures.password()
        })

      assert {:ok, result} = run(:create_upstream_client_cert, args, tenant, :tenant_admin)

      assert result.fingerprint_sha256 == fx.client.fingerprint_sha256
      refute_key_material(result)
    end
  end

  describe "create_upstream_client_cert — error mapping" do
    test "unparseable cert PEM → invalid_pem", %{tenant: tenant, fx: fx} do
      valid_args(fx, %{cert_pem: "not a certificate"})
      |> assert_create_error(tenant, ~r/invalid_?pem/i)
    end

    test "PKCS12-style non-PEM input → pem_required with conversion guidance", %{
      tenant: tenant,
      fx: fx
    } do
      p12ish = Base.encode64(:crypto.strong_rand_bytes(600))

      error =
        valid_args(fx, %{cert_pem: p12ish})
        |> assert_create_error(tenant, ~r/pem_?required/i)

      assert error_text(error) =~ "openssl pkcs12"
    end

    test "encrypted key without password → password_required", %{tenant: tenant, fx: fx} do
      valid_args(fx, %{key_pem: fx.client.key_pem_traditional_encrypted})
      |> assert_create_error(tenant, ~r/password_?required/i)
    end

    test "encrypted key with wrong password → wrong_password, password not echoed", %{
      tenant: tenant,
      fx: fx
    } do
      error =
        valid_args(fx, %{
          key_pem: fx.client.key_pem_traditional_encrypted,
          key_password: "definitely-wrong-hunter2"
        })
        |> assert_create_error(tenant, ~r/wrong_?password/i)

      refute error_text(error) =~ "definitely-wrong-hunter2"
    end

    test "scrypt-encrypted key → unsupported_key_encryption with conversion guidance", %{
      tenant: tenant,
      fx: fx
    } do
      error =
        valid_args(fx, %{
          key_pem: MtlsFixtures.scrypt_key_pem(),
          key_password: MtlsFixtures.password()
        })
        |> assert_create_error(tenant, ~r/unsupported_?key_?encryption/i)

      assert error_text(error) =~ "openssl pkcs8"
    end

    test "key from a different certificate → key_mismatch", %{tenant: tenant, fx: fx} do
      {key_type, key_der} = fx.server.key
      key_entity = :public_key.der_decode(key_type, key_der)

      other_key_pem =
        :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])

      valid_args(fx, %{key_pem: other_key_pem})
      |> assert_create_error(tenant, ~r/key_?mismatch/i)
    end

    test "expired leaf → certificate_expired", %{tenant: tenant, fx: fx} do
      expired = MtlsFixtures.expired_client()

      valid_args(fx, %{cert_pem: expired.cert_pem, chain_pem: nil, key_pem: expired.key_pem})
      |> assert_create_error(tenant, ~r/certificate_?expired/i)
    end

    test "chain that cannot be linked to the leaf → broken_chain", %{tenant: tenant, fx: fx} do
      unrelated_chain =
        :public_key.pem_encode([{:Certificate, fx.server.cert_der, :not_encrypted}])

      valid_args(fx, %{chain_pem: unrelated_chain})
      |> assert_create_error(tenant, ~r/broken_?chain/i)
    end

    test "invalid host patterns → invalid_host_pattern", %{tenant: tenant, fx: fx} do
      valid_args(fx, %{host_patterns: ["*."]})
      |> assert_create_error(tenant, ~r/invalid_?host_?pattern/i)
    end

    test "key material is never reflected, even when the key itself is the invalid part", %{
      tenant: tenant,
      fx: fx
    } do
      # assert_create_error already refutes "PRIVATE KEY" in the error text;
      # this case makes the KEY the offending input to make that refutation
      # bite (a plaintext key + garbage would leak via a naive inspect).
      valid_args(fx, %{key_pem: "-----BEGIN GARBAGE-----"})
      |> assert_create_error(tenant, ~r/invalid_?pem/i)
    end

    test "nothing is persisted on a failed create", %{tenant: tenant, fx: fx} do
      assert {:error, _} =
               run(
                 :create_upstream_client_cert,
                 valid_args(fx, %{cert_pem: "junk"}),
                 tenant,
                 :tenant_admin
               )

      assert {:ok, []} =
               Ash.read(UpstreamClientCertificate, tenant: tenant.id, authorize?: false)
    end
  end

  describe "delete_upstream_client_cert" do
    test "tenant_admin deletes; the certificate is gone", %{tenant: tenant, fx: fx} do
      cert = create_cert!(tenant, fx)

      assert {:ok, %{deleted: true}} =
               run(
                 :delete_upstream_client_cert,
                 %{certificate_id: cert.id},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, nil} =
               Ash.get(UpstreamClientCertificate, cert.id,
                 tenant: tenant.id,
                 authorize?: false,
                 error?: false
               )
    end

    test "unknown id → error", %{tenant: tenant} do
      assert {:error, _} =
               run(
                 :delete_upstream_client_cert,
                 %{certificate_id: Ash.UUID.generate()},
                 tenant,
                 :tenant_admin
               )
    end

    test "cannot delete another tenant's certificate", %{tenant: tenant, fx: fx} do
      cert = create_cert!(tenant, fx)
      other_tenant = TestHelpers.create_tenant()

      assert {:error, _} =
               run(
                 :delete_upstream_client_cert,
                 %{certificate_id: cert.id},
                 other_tenant,
                 :tenant_admin
               )

      assert {:ok, _still_there} =
               Ash.get(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end
  end

  describe "activate / deactivate_upstream_client_cert" do
    test "deactivate then activate flips the flag; outputs are metadata only", %{
      tenant: tenant,
      fx: fx
    } do
      cert = create_cert!(tenant, fx)
      assert cert.active

      assert {:ok, deactivated} =
               run(
                 :deactivate_upstream_client_cert,
                 %{certificate_id: cert.id},
                 tenant,
                 :tenant_admin
               )

      assert deactivated.active == false
      refute_key_material(deactivated)

      assert {:ok, %{active: false}} =
               Ash.get(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)

      assert {:ok, activated} =
               run(
                 :activate_upstream_client_cert,
                 %{certificate_id: cert.id},
                 tenant,
                 :tenant_admin
               )

      assert activated.active == true
      refute_key_material(activated)

      assert {:ok, %{active: true}} =
               Ash.get(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end

    test "unknown id → error", %{tenant: tenant} do
      for action <- [:activate_upstream_client_cert, :deactivate_upstream_client_cert] do
        assert {:error, _} =
                 run(action, %{certificate_id: Ash.UUID.generate()}, tenant, :tenant_admin)
      end
    end
  end

  describe "policy enforcement (member vs admin)" do
    test "write tools are denied for test_admin and log_viewer", %{tenant: tenant, fx: fx} do
      cert = create_cert!(tenant, fx)

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :create_upstream_client_cert,
                   valid_args(fx, %{name: "nope-#{role}"}),
                   tenant,
                   role
                 )

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:delete_upstream_client_cert, %{certificate_id: cert.id}, tenant, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:activate_upstream_client_cert, %{certificate_id: cert.id}, tenant, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:deactivate_upstream_client_cert, %{certificate_id: cert.id}, tenant, role)
      end

      # Nothing was mutated by the denied calls.
      assert {:ok, %{active: true}} =
               Ash.get(UpstreamClientCertificate, cert.id, tenant: tenant.id, authorize?: false)
    end
  end
end
