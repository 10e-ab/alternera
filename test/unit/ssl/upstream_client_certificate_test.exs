defmodule Alternera.SSL.UpstreamClientCertificateTest do
  @moduledoc """
  T002 — resource/validation contract for
  `Alternera.SSL.UpstreamClientCertificate`
  (specs/028-upstream-mtls-client/contracts/client_certificates_api.md,
  data-model.md validation rules 1–9).

  Written TDD-first: fails with UndefinedFunctionError until T007–T010
  land the resource, its create-change, and the migration.
  """
  use Alternera.DataCase, async: true

  alias Alternera.SSL.UpstreamClientCertificate
  alias Alternera.Test.MtlsFixtures
  alias Alternera.TestHelpers
  alias Alternera.Vault
  alias Ash.Resource.Info

  alias Alternera.SSL.Errors.{
    BrokenChain,
    CertificateExpired,
    CertificateNotYetValid,
    InvalidHostPattern,
    InvalidPem,
    KeyMismatch,
    PasswordRequired,
    PemRequired,
    UnsupportedKeyEncryption,
    WrongPassword
  }

  setup do
    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()

    # create_user(current_tenant_id:) already creates a tenant_admin
    # membership (TestHelpers.maybe_set_current_tenant/2).
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    {:ok, fx: fx, tenant: tenant, admin: admin}
  end

  # A member with a non-admin role: helpers can't do this in one call —
  # maybe_set_current_tenant hardcodes tenant_admin — so build it manually.
  defp create_viewer(tenant) do
    viewer = TestHelpers.create_user()
    TestHelpers.create_membership(viewer, tenant, "log_viewer")

    Ash.update!(viewer, %{current_tenant_id: tenant.id},
      action: :set_current_tenant,
      authorize?: false
    )
  end

  defp valid_params(fx, overrides \\ %{}) do
    Map.merge(
      %{
        name: "acme-ingest",
        cert_pem: fx.client.cert_pem,
        chain_pem: fx.client.chain_pem,
        key_pem: fx.client.key_pem_plain,
        host_patterns: ["eu1.ingest.example.com", "*.ingest.example.com"]
      },
      overrides
    )
  end

  defp create_cert(params, %{tenant: tenant, admin: admin}) do
    UpstreamClientCertificate
    |> Ash.Changeset.for_create(:create, params,
      actor: admin,
      tenant: tenant.id,
      authorize?: true
    )
    |> Ash.create()
  end

  defp create_cert!(params, ctx) do
    {:ok, cert} = create_cert(params, ctx)
    cert
  end

  defp assert_error({:error, error}, error_module) do
    errors =
      case error do
        %{errors: errors} -> errors
        other -> [other]
      end

    assert Enum.any?(errors, &is_struct(&1, error_module)),
           "expected #{inspect(error_module)} in #{inspect(errors, limit: 5)}"
  end

  defp assert_error(other, error_module) do
    flunk("expected {:error, #{inspect(error_module)}}, got: #{inspect(other, limit: 5)}")
  end

  describe "create — happy paths" do
    test "plaintext key: derives metadata, encrypts key, defaults active", ctx do
      cert = create_cert!(valid_params(ctx.fx), ctx)

      assert cert.name == "acme-ingest"
      assert cert.subject =~ "client Peer cert"
      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
      assert cert.fingerprint_sha256 =~ ~r/^[0-9a-f]{64}$/
      assert is_binary(cert.serial_number)
      assert cert.key_type =~ ~r/rsa/i
      assert %DateTime{} = cert.valid_from
      assert %DateTime{} = cert.valid_until
      assert DateTime.compare(cert.valid_until, DateTime.utc_now()) == :gt
      assert cert.active == true
      assert cert.host_patterns == ["eu1.ingest.example.com", "*.ingest.example.com"]

      # Key is Vault-encrypted at rest — decryptable by us, never plaintext.
      assert is_binary(cert.key_pem_encrypted)
      refute cert.key_pem_encrypted =~ "PRIVATE KEY"
      assert {:ok, decrypted} = Vault.safe_decrypt(cert.key_pem_encrypted)
      assert decrypted =~ "PRIVATE KEY"
    end

    test "key_pem_encrypted is not a public attribute", _ctx do
      attribute = Info.attribute(UpstreamClientCertificate, :key_pem_encrypted)
      assert attribute.public? == false
      assert attribute.sensitive? == true
    end

    test "traditional encrypted PEM key + password", ctx do
      cert =
        create_cert!(
          valid_params(ctx.fx, %{
            key_pem: ctx.fx.client.key_pem_traditional_encrypted,
            key_password: MtlsFixtures.password()
          }),
          ctx
        )

      # Same keypair as the plaintext upload — same leaf, same fingerprint.
      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
      assert {:ok, decrypted} = Vault.safe_decrypt(cert.key_pem_encrypted)
      # Stored DECRYPTED (then Vault-wrapped): no PEM-level encryption headers.
      refute decrypted =~ "ENCRYPTED"
      refute decrypted =~ "Proc-Type"
    end

    test "PKCS#8 PBES2 encrypted key + password", ctx do
      cert =
        create_cert!(
          valid_params(ctx.fx, %{
            key_pem: ctx.fx.client.key_pem_pkcs8_encrypted,
            key_password: MtlsFixtures.password()
          }),
          ctx
        )

      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
    end

    test "password supplied for a plaintext key is ignored, not an error", ctx do
      cert =
        create_cert!(
          valid_params(ctx.fx, %{key_pem: ctx.fx.client.key_pem_plain, key_password: "unused"}),
          ctx
        )

      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
    end

    test "chain uploaded in reversed order is normalized leaf-side-first", ctx do
      deep = MtlsFixtures.deep_client()

      cert =
        create_cert!(
          %{
            name: "deep-chain",
            cert_pem: deep.cert_pem,
            chain_pem: deep.chain_pem_reversed,
            key_pem: deep.key_pem,
            host_patterns: ["deep.example.com"]
          },
          ctx
        )

      assert cert.chain_pem == deep.chain_pem_ordered
    end

    test "chain is optional (leaf directly under a root the upstream trusts)", ctx do
      cert = create_cert!(valid_params(ctx.fx, %{chain_pem: nil}), ctx)
      assert cert.fingerprint_sha256 == ctx.fx.client.fingerprint_sha256
    end
  end

  describe "create — distinct validation errors" do
    test "unparseable leaf PEM → InvalidPem", ctx do
      valid_params(ctx.fx, %{cert_pem: "not a certificate"})
      |> create_cert(ctx)
      |> assert_error(InvalidPem)
    end

    test "unparseable chain PEM → InvalidPem", ctx do
      valid_params(ctx.fx, %{chain_pem: "garbage chain"})
      |> create_cert(ctx)
      |> assert_error(InvalidPem)
    end

    test "PKCS12-style non-PEM input → PemRequired with conversion guidance", ctx do
      # What a user gets by base64ing a .p12 — no PEM armor anywhere.
      p12ish = Base.encode64(:crypto.strong_rand_bytes(600))

      result = create_cert(valid_params(ctx.fx, %{cert_pem: p12ish}), ctx)
      assert_error(result, PemRequired)

      {:error, error} = result
      assert Exception.message(error) =~ "openssl pkcs12"
    end

    test "encrypted key without password → PasswordRequired (both encodings)", ctx do
      for key_pem <- [
            ctx.fx.client.key_pem_traditional_encrypted,
            ctx.fx.client.key_pem_pkcs8_encrypted
          ] do
        valid_params(ctx.fx, %{key_pem: key_pem})
        |> create_cert(ctx)
        |> assert_error(PasswordRequired)
      end
    end

    test "encrypted key with wrong password → WrongPassword (both encodings)", ctx do
      for key_pem <- [
            ctx.fx.client.key_pem_traditional_encrypted,
            ctx.fx.client.key_pem_pkcs8_encrypted
          ] do
        valid_params(ctx.fx, %{key_pem: key_pem, key_password: "definitely-wrong"})
        |> create_cert(ctx)
        |> assert_error(WrongPassword)
      end
    end

    test "scrypt-encrypted PKCS#8 → UnsupportedKeyEncryption even with the right password",
         ctx do
      result =
        create_cert(
          valid_params(ctx.fx, %{
            key_pem: MtlsFixtures.scrypt_key_pem(),
            key_password: MtlsFixtures.password()
          }),
          ctx
        )

      assert_error(result, UnsupportedKeyEncryption)

      {:error, error} = result
      assert Exception.message(error) =~ "openssl pkcs8"
    end

    test "key from a different certificate → KeyMismatch", ctx do
      {key_type, key_der} = ctx.fx.server.key
      key_entity = :public_key.der_decode(key_type, key_der)
      other_key_pem = :public_key.pem_encode([:public_key.pem_entry_encode(key_type, key_entity)])

      valid_params(ctx.fx, %{key_pem: other_key_pem})
      |> create_cert(ctx)
      |> assert_error(KeyMismatch)
    end

    test "expired leaf → CertificateExpired", ctx do
      expired = MtlsFixtures.expired_client()

      valid_params(ctx.fx, %{cert_pem: expired.cert_pem, chain_pem: nil, key_pem: expired.key_pem})
      |> create_cert(ctx)
      |> assert_error(CertificateExpired)
    end

    test "not-yet-valid leaf → CertificateNotYetValid", ctx do
      # A cert pre-staged with a future notBefore must be refused at UPLOAD:
      # otherwise it becomes immediately selectable and every dial to a
      # matching host fails at request time with a confusing
      # client_cert_rejected instead of a clear validation error.
      future = MtlsFixtures.not_yet_valid_client()

      valid_params(ctx.fx, %{cert_pem: future.cert_pem, chain_pem: nil, key_pem: future.key_pem})
      |> create_cert(ctx)
      |> assert_error(CertificateNotYetValid)
    end

    test "chain that cannot be linked to the leaf → BrokenChain", ctx do
      unrelated_chain =
        :public_key.pem_encode([{:Certificate, ctx.fx.server.cert_der, :not_encrypted}])

      valid_params(ctx.fx, %{chain_pem: unrelated_chain})
      |> create_cert(ctx)
      |> assert_error(BrokenChain)
    end

    test "invalid host patterns → InvalidHostPattern", ctx do
      for patterns <- [
            [],
            [""],
            ["*."],
            ["foo.*"],
            ["*.example.com", "*"],
            ["*.0.0.1"],
            ["**.example.com"],
            ["api..example.com"],
            ["api.example.com:8443"],
            ["^api\\d+\\.example\\.com$"]
          ] do
        valid_params(ctx.fx, %{host_patterns: patterns})
        |> create_cert(ctx)
        |> assert_error(InvalidHostPattern)
      end
    end

    # Feature 044: the patterns are HostPattern exact + suffix tiers, so a
    # one-label suffix, mixed case and IP literals are accepted.
    test "validate_host_patterns/1 accepts exact hosts and *.suffix patterns" do
      alias Alternera.SSL.UpstreamClientCertificateValidation, as: Validation

      for patterns <- [
            ["eu1.ingest.example.com", "*.ingest.example.com"],
            ["*.com"],
            ["API.Example.com", "*.Example.COM"],
            ["10.0.0.1", "[::1]"],
            ["localhost"]
          ] do
        assert Validation.validate_host_patterns(patterns) == :ok, inspect(patterns)
      end
    end

    test "nothing is persisted on a failed create", ctx do
      {:error, _} = create_cert(valid_params(ctx.fx, %{key_pem: "junk"}), ctx)

      assert {:ok, []} =
               Ash.read(UpstreamClientCertificate,
                 actor: ctx.admin,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
    end
  end

  describe "update / lifecycle" do
    test "update changes name, description, host_patterns", ctx do
      cert = create_cert!(valid_params(ctx.fx), ctx)

      {:ok, updated} =
        cert
        |> Ash.Changeset.for_update(
          :update,
          %{name: "renamed", description: "d", host_patterns: ["only.example.com"]},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      assert updated.name == "renamed"
      assert updated.host_patterns == ["only.example.com"]
      # Material untouched.
      assert updated.fingerprint_sha256 == cert.fingerprint_sha256
      assert updated.cert_pem == cert.cert_pem
    end

    test "update refuses certificate material (immutable — rotation is create+delete)", ctx do
      cert = create_cert!(valid_params(ctx.fx), ctx)
      deep = MtlsFixtures.deep_client()

      assert {:error, _} =
               cert
               |> Ash.Changeset.for_update(:update, %{cert_pem: deep.cert_pem},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
               |> Ash.update()
    end

    test "deactivate and activate flip the active flag", ctx do
      cert = create_cert!(valid_params(ctx.fx), ctx)
      assert cert.active

      {:ok, cert} =
        cert
        |> Ash.Changeset.for_update(:deactivate, %{},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      refute cert.active

      {:ok, cert} =
        cert
        |> Ash.Changeset.for_update(:activate, %{},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.update()

      assert cert.active
    end

    test "destroy removes the certificate", ctx do
      cert = create_cert!(valid_params(ctx.fx), ctx)

      :ok =
        cert
        |> Ash.Changeset.for_destroy(:destroy, %{},
          actor: ctx.admin,
          tenant: ctx.tenant.id,
          authorize?: true
        )
        |> Ash.destroy!()

      assert {:ok, []} =
               Ash.read(UpstreamClientCertificate,
                 actor: ctx.admin,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
    end
  end

  describe "policies" do
    test "non-admin member can read but not create", ctx do
      viewer = create_viewer(ctx.tenant)

      _cert = create_cert!(valid_params(ctx.fx), ctx)

      assert {:ok, [_]} =
               Ash.read(UpstreamClientCertificate,
                 actor: viewer,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamClientCertificate
               |> Ash.Changeset.for_create(
                 :create,
                 valid_params(ctx.fx),
                 actor: viewer,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
               |> Ash.create()
    end

    # The key is decrypted after authorization: a refused caller gets 403,
    # not the outcome of a decryption (whose cost the upload chooses) the
    # node should never have run for it.
    test "a refused create decrypts nothing: Forbidden, not a key error", ctx do
      viewer = create_viewer(ctx.tenant)

      params =
        valid_params(ctx.fx, %{
          key_pem: ctx.fx.client.key_pem_pkcs8_encrypted,
          key_password: "not-the-password"
        })

      changeset =
        Ash.Changeset.for_create(UpstreamClientCertificate, :create, params,
          actor: viewer,
          tenant: ctx.tenant.id,
          authorize?: true
        )

      assert changeset.valid?
      assert Ash.Changeset.get_attribute(changeset, :key_pem_encrypted) == nil

      assert {:error, %Ash.Error.Forbidden{}} = Ash.create(changeset)
    end

    test "admin of another tenant sees nothing and cannot create here", ctx do
      other_tenant = TestHelpers.create_tenant()

      other_admin = TestHelpers.create_user(%{current_tenant_id: other_tenant.id})

      _cert = create_cert!(valid_params(ctx.fx), ctx)

      assert {:ok, []} =
               Ash.read(UpstreamClientCertificate,
                 actor: other_admin,
                 tenant: other_tenant.id,
                 authorize?: true
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               UpstreamClientCertificate
               |> Ash.Changeset.for_create(
                 :create,
                 valid_params(ctx.fx),
                 actor: other_admin,
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
               |> Ash.create()
    end

    test "system actor bypasses policies (cache loader path)", ctx do
      _cert = create_cert!(valid_params(ctx.fx), ctx)

      assert {:ok, [_]} =
               Ash.read(UpstreamClientCertificate,
                 actor: Alternera.SystemActor.new(),
                 tenant: ctx.tenant.id,
                 authorize?: true
               )
    end
  end
end
