defmodule AlterneraProxy.SSL.ServerCertificateValidationTest do
  @moduledoc """
  Contract tests for the future pure module
  `AlterneraProxy.SSL.ServerCertificateValidation` (026 T007, FR-013).

  API the implementation must conform to:

      validate(cert_pem, chain_pem_or_nil, key_pem) ::
        {:ok, %{
          subjects: [String.t()],           # CN + SAN DNS entries
          not_before: DateTime.t(),
          not_after: DateTime.t(),
          fingerprint_sha256: String.t()    # SHA-256 of the leaf DER
        }}
        | {:error, :invalid_pem | :key_mismatch | :certificate_expired}

  Error taxonomy per contracts/server_certificates_api.md:

    * any unparsable PEM part (leaf, chain element, or key) → `:invalid_pem`
    * key does not match the leaf public key → `:key_mismatch`
    * `not_after` in the past at upload time → `:certificate_expired`

  Chain elements only need to PARSE (research.md R9) — no chain-of-trust
  verification is part of this contract.

  Fixtures are generated in `setup_all` with `:public_key` (no extra deps):
  EC (secp256r1) self-signed certs built from OTP records.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.ServerCertificateValidation

  require Record

  @hrl "public_key/include/public_key.hrl"

  Record.defrecordp(
    :otp_tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: @hrl)
  )

  Record.defrecordp(
    :signature_algorithm,
    :SignatureAlgorithm,
    Record.extract(:SignatureAlgorithm, from_lib: @hrl)
  )

  Record.defrecordp(:validity, :Validity, Record.extract(:Validity, from_lib: @hrl))

  Record.defrecordp(
    :otp_subject_public_key_info,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: @hrl)
  )

  Record.defrecordp(
    :public_key_algorithm,
    :PublicKeyAlgorithm,
    Record.extract(:PublicKeyAlgorithm, from_lib: @hrl)
  )

  Record.defrecordp(
    :attribute_type_and_value,
    :AttributeTypeAndValue,
    Record.extract(:AttributeTypeAndValue, from_lib: @hrl)
  )

  Record.defrecordp(:extension, :Extension, Record.extract(:Extension, from_lib: @hrl))
  Record.defrecordp(:ec_private_key, :ECPrivateKey, Record.extract(:ECPrivateKey, from_lib: @hrl))
  Record.defrecordp(:ec_point, :ECPoint, Record.extract(:ECPoint, from_lib: @hrl))

  # OIDs
  @cn_oid {2, 5, 4, 3}
  @san_oid {2, 5, 29, 17}
  @ec_public_key_oid {1, 2, 840, 10_045, 2, 1}
  @secp256r1_oid {1, 2, 840, 10_045, 3, 1, 7}
  @ecdsa_with_sha256_oid {1, 2, 840, 10_045, 4, 3, 2}

  @valid_not_before ~U[2026-01-01 00:00:00Z]
  @valid_not_after ~U[2036-01-01 00:00:00Z]

  setup_all do
    key = new_ec_key()
    other_ec_key = new_ec_key()
    rsa_key = :public_key.generate_key({:rsa, 2048, 65_537})

    {valid_cert_pem, valid_der} =
      self_signed_cert("unit.test.local", ["unit.test.local", "alt.test.local"], key,
        not_before: ~c"260101000000Z",
        not_after: ~c"360101000000Z"
      )

    {expired_cert_pem, _expired_der} =
      self_signed_cert("expired.test.local", ["expired.test.local"], key,
        not_before: ~c"200101000000Z",
        not_after: ~c"210101000000Z"
      )

    {future_cert_pem, _future_der} =
      self_signed_cert("future.test.local", ["future.test.local"], key,
        not_before: ~c"350101000000Z",
        not_after: ~c"360101000000Z"
      )

    # A second, independent self-signed cert usable as a parseable chain element.
    {chain_cert_pem, _chain_der} =
      self_signed_cert("chain-ca.test.local", ["chain-ca.test.local"], other_ec_key,
        not_before: ~c"260101000000Z",
        not_after: ~c"360101000000Z"
      )

    %{
      key: key,
      key_pem: ec_key_pem(key),
      other_ec_key_pem: ec_key_pem(other_ec_key),
      rsa_key_pem: rsa_key_pem(rsa_key),
      valid_cert_pem: valid_cert_pem,
      valid_der: valid_der,
      expired_cert_pem: expired_cert_pem,
      future_cert_pem: future_cert_pem,
      chain_cert_pem: chain_cert_pem
    }
  end

  describe "validate/3 success" do
    test "valid self-signed cert + matching key returns derived metadata", ctx do
      assert {:ok, meta} =
               ServerCertificateValidation.validate(ctx.valid_cert_pem, nil, ctx.key_pem)

      assert is_list(meta.subjects)
      assert "unit.test.local" in meta.subjects
      assert "alt.test.local" in meta.subjects

      assert DateTime.compare(meta.not_before, @valid_not_before) == :eq
      assert DateTime.compare(meta.not_after, @valid_not_after) == :eq
    end

    test "EC key WITHOUT an embedded public key still matches (derived from scalar)", ctx do
      # RFC 5915 makes the ECPrivateKey publicKey field OPTIONAL and some
      # exporters omit it. The matching key for the cert must not be rejected as
      # :key_mismatch just because the point isn't embedded — it's derived from
      # the private scalar + curve.
      key_no_pub = ec_private_key(ctx.key, publicKey: :asn1_NOVALUE)

      key_no_pub_pem =
        :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, key_no_pub)])

      # sanity: the PEM really has no embedded public key
      assert ec_private_key(
               :public_key.pem_entry_decode(hd(:public_key.pem_decode(key_no_pub_pem))),
               :publicKey
             ) in [:asn1_NOVALUE, :undefined]

      assert {:ok, _meta} =
               ServerCertificateValidation.validate(ctx.valid_cert_pem, nil, key_no_pub_pem)
    end

    test "fingerprint_sha256 is the SHA-256 of the leaf DER", ctx do
      assert {:ok, meta} =
               ServerCertificateValidation.validate(ctx.valid_cert_pem, nil, ctx.key_pem)

      expected = :crypto.hash(:sha256, ctx.valid_der) |> Base.encode16(case: :lower)

      assert is_binary(meta.fingerprint_sha256)
      assert normalize_fingerprint(meta.fingerprint_sha256) == expected
    end

    test "a parseable chain PEM is accepted", ctx do
      assert {:ok, meta} =
               ServerCertificateValidation.validate(
                 ctx.valid_cert_pem,
                 ctx.chain_cert_pem,
                 ctx.key_pem
               )

      assert "unit.test.local" in meta.subjects
    end
  end

  describe "validate/3 error taxonomy" do
    test "garbage leaf PEM is :invalid_pem", ctx do
      assert {:error, :invalid_pem} =
               ServerCertificateValidation.validate("not a pem at all", nil, ctx.key_pem)
    end

    test "empty leaf PEM is :invalid_pem", ctx do
      assert {:error, :invalid_pem} =
               ServerCertificateValidation.validate("", nil, ctx.key_pem)
    end

    test "PEM-framed non-certificate garbage is :invalid_pem", ctx do
      garbage =
        "-----BEGIN CERTIFICATE-----\n" <>
          Base.encode64("definitely not DER") <>
          "\n-----END CERTIFICATE-----\n"

      assert {:error, :invalid_pem} =
               ServerCertificateValidation.validate(garbage, nil, ctx.key_pem)
    end

    test "garbage key PEM is :invalid_pem", ctx do
      assert {:error, :invalid_pem} =
               ServerCertificateValidation.validate(ctx.valid_cert_pem, nil, "not a key")
    end

    test "garbage chain PEM is :invalid_pem", ctx do
      assert {:error, :invalid_pem} =
               ServerCertificateValidation.validate(
                 ctx.valid_cert_pem,
                 "not a chain",
                 ctx.key_pem
               )
    end

    test "an EC key that is not the leaf's key is :key_mismatch", ctx do
      assert {:error, :key_mismatch} =
               ServerCertificateValidation.validate(
                 ctx.valid_cert_pem,
                 nil,
                 ctx.other_ec_key_pem
               )
    end

    test "an RSA key against an EC-keyed leaf is :key_mismatch", ctx do
      assert {:error, :key_mismatch} =
               ServerCertificateValidation.validate(ctx.valid_cert_pem, nil, ctx.rsa_key_pem)
    end

    test "a cert whose not_after has passed is :certificate_expired", ctx do
      assert {:error, :certificate_expired} =
               ServerCertificateValidation.validate(ctx.expired_cert_pem, nil, ctx.key_pem)
    end

    test "a cert whose not_before is still ahead is :certificate_not_yet_valid", ctx do
      assert {:error, {:certificate_not_yet_valid, ~U[2035-01-01 00:00:00Z]}} =
               ServerCertificateValidation.validate(ctx.future_cert_pem, nil, ctx.key_pem)
    end
  end

  ## ── fixture generation (pure :public_key, no extra deps) ─────────────────

  defp new_ec_key do
    :public_key.generate_key({:namedCurve, @secp256r1_oid})
  end

  defp ec_key_pem(key) do
    :public_key.pem_encode([:public_key.pem_entry_encode(:ECPrivateKey, key)])
  end

  defp rsa_key_pem(key) do
    :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)])
  end

  # Builds a self-signed EC certificate with CN=`cn` and DNS SANs `sans`.
  # Returns `{pem, der}`.
  defp self_signed_cert(cn, sans, key, opts) do
    pub_point = ec_private_key(key, :publicKey)

    spki =
      otp_subject_public_key_info(
        algorithm:
          public_key_algorithm(
            algorithm: @ec_public_key_oid,
            parameters: {:namedCurve, @secp256r1_oid}
          ),
        subjectPublicKey: ec_point(point: pub_point)
      )

    subject =
      {:rdnSequence, [[attribute_type_and_value(type: @cn_oid, value: {:utf8String, cn})]]}

    san_extension =
      extension(
        extnID: @san_oid,
        critical: false,
        extnValue: Enum.map(sans, fn dns -> {:dNSName, String.to_charlist(dns)} end)
      )

    tbs =
      otp_tbs_certificate(
        version: :v3,
        serialNumber: System.unique_integer([:positive]),
        signature:
          signature_algorithm(algorithm: @ecdsa_with_sha256_oid, parameters: :asn1_NOVALUE),
        issuer: subject,
        validity:
          validity(
            notBefore: {:utcTime, Keyword.fetch!(opts, :not_before)},
            notAfter: {:utcTime, Keyword.fetch!(opts, :not_after)}
          ),
        subject: subject,
        subjectPublicKeyInfo: spki,
        extensions: [san_extension]
      )

    der = :public_key.pkix_sign(tbs, key)
    pem = :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
    {pem, der}
  end

  defp normalize_fingerprint(fingerprint) do
    fingerprint
    |> String.replace(":", "")
    |> String.downcase()
  end
end
