defmodule AlterneraProxy.SSL.LeafCertificateMinterTest do
  @moduledoc """
  Unit tests for `AlterneraProxy.SSL.LeafCertificateMinter` — the leaf minter
  behind `ServerCertificate.:generate_from_tenant_ca`.

  Pure: no database, no Ash. Throwaway CAs are generated once in `setup_all`
  with `openssl` into a tmp directory (the same toolchain the minter itself
  uses), and every assertion about a minted leaf goes through
  `AlterneraProxy.SSL.ServerCertificateValidation`, which is what the create
  action uses to derive metadata — so these tests assert the same view of the
  certificate that the persisted row will have.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.LeafCertificateMinter
  alias AlterneraProxy.SSL.ServerCertificateValidation

  setup_all do
    dir = Path.join([System.tmp_dir!(), "alternera-minter-test", Ash.UUID.generate()])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    ca = generate_ca(dir, "ca", 3650)
    short_ca = generate_ca(dir, "short-ca", 10)

    {:ok, ca: ca, short_ca: short_ca, expired_ca_pem: expired_ca_pem()}
  end

  describe "mint/4 happy path" do
    test "covers every requested subject, including wildcards, with a matching key", %{ca: ca} do
      subjects = ["api.acme.example", "*.acme.example", "acme.example"]

      assert {:ok, %{cert_pem: cert_pem, key_pem: key_pem}} =
               LeafCertificateMinter.mint(subjects, ca.cert_pem, ca.key_pem)

      assert cert_pem =~ "BEGIN CERTIFICATE"
      assert key_pem =~ "PRIVATE KEY"

      # validate/3 fails with :key_mismatch unless the key belongs to the
      # leaf, so a successful call proves the pair is coherent.
      assert {:ok, meta} = ServerCertificateValidation.validate(cert_pem, ca.cert_pem, key_pem)

      # CN is the first subject and is deduplicated against the SAN list, so
      # the derived subjects are exactly what was requested.
      assert meta.subjects == subjects
      assert is_binary(meta.fingerprint_sha256)
      assert DateTime.compare(meta.not_after, DateTime.utc_now()) == :gt
    end

    test "truncates a Common Name longer than 64 characters but keeps the full SAN", %{ca: ca} do
      long_subject = String.duplicate("a", 60) <> ".subdomain.acme.example"
      assert String.length(long_subject) > 64

      assert {:ok, minted} = LeafCertificateMinter.mint([long_subject], ca.cert_pem, ca.key_pem)

      assert {:ok, meta} =
               ServerCertificateValidation.validate(minted.cert_pem, nil, minted.key_pem)

      # CN is capped at the X.509 limit; the SAN carries the authoritative name.
      assert [cn, san] = meta.subjects
      assert cn == String.slice(long_subject, 0, 64)
      assert String.length(cn) == 64
      assert san == long_subject
    end
  end

  describe "mint/4 validity" do
    test "defaults to 365 days", %{ca: ca} do
      assert {:ok, minted} =
               LeafCertificateMinter.mint(["default.acme.example"], ca.cert_pem, ca.key_pem)

      assert validity_days(minted.cert_pem) == 365
    end

    test "caps validity at 398 days when more is requested", %{ca: ca} do
      assert {:ok, minted} =
               LeafCertificateMinter.mint(["capped.acme.example"], ca.cert_pem, ca.key_pem,
                 validity_days: 3650
               )

      assert validity_days(minted.cert_pem) == 398
    end

    test "caps validity at the signing CA's remaining lifetime", %{short_ca: ca} do
      assert {:ok, minted} =
               LeafCertificateMinter.mint(["short.acme.example"], ca.cert_pem, ca.key_pem,
                 validity_days: 365
               )

      # The CA has ~10 days left; the leaf must not outlive it.
      assert validity_days(minted.cert_pem) <= 10
      assert validity_days(minted.cert_pem) >= 8

      assert {:ok, _not_before, leaf_not_after} =
               ServerCertificateValidation.certificate_window(minted.cert_pem)

      assert {:ok, _ca_not_before, ca_not_after} =
               ServerCertificateValidation.certificate_window(ca.cert_pem)

      assert DateTime.compare(leaf_not_after, ca_not_after) in [:lt, :eq]
    end

    test "refuses to mint from an already-expired CA", %{
      ca: ca,
      expired_ca_pem: expired_ca_pem
    } do
      # The CA key is never reached — validity is resolved first.
      assert {:error, :ca_expired} =
               LeafCertificateMinter.mint(["expired.acme.example"], expired_ca_pem, ca.key_pem)
    end

    test "reports an unreadable CA certificate as :invalid_ca_pem", %{ca: ca} do
      assert {:error, :invalid_ca_pem} =
               LeafCertificateMinter.mint(["x.acme.example"], "not a certificate", ca.key_pem)
    end
  end

  describe "mint/4 with a passphrase-protected CA key" do
    # `openssl` asks for the passphrase and waits for it; nothing here can
    # answer, so without a refusal the caller waits forever.
    @tag :capture_log
    @tag timeout: 20_000
    test "fails instead of waiting for a passphrase", %{ca: ca} do
      assert {:error, {:openssl_failed, :sign_certificate, _status}} =
               LeafCertificateMinter.mint(
                 ["locked.acme.example"],
                 ca.cert_pem,
                 encrypt_key(ca.key_pem)
               )
    end
  end

  describe "mint/4 subject validation" do
    test "rejects subjects that are not usable DNS names", %{ca: ca} do
      invalid = [
        "not a hostname",
        "acme.example; rm -rf /",
        "api.$(whoami).acme.example",
        "api.*.acme.example",
        "*.*.acme.example",
        "-leading-hyphen.acme.example",
        "",
        "   ",
        :not_a_binary
      ]

      for subject <- invalid do
        assert {:error, {:invalid_subject, ^subject}} =
                 LeafCertificateMinter.mint([subject], ca.cert_pem, ca.key_pem),
               "expected #{inspect(subject)} to be rejected"
      end
    end

    test "rejects a subject list containing one bad entry", %{ca: ca} do
      assert {:error, {:invalid_subject, "bad host"}} =
               LeafCertificateMinter.mint(
                 ["good.acme.example", "bad host"],
                 ca.cert_pem,
                 ca.key_pem
               )
    end

    test "rejects an empty subject list", %{ca: ca} do
      assert {:error, :no_subjects} = LeafCertificateMinter.mint([], ca.cert_pem, ca.key_pem)
    end

    test "rejects non-list / non-binary arguments", %{ca: ca} do
      assert {:error, :invalid_arguments} =
               LeafCertificateMinter.mint("api.acme.example", ca.cert_pem, ca.key_pem)

      assert {:error, :invalid_arguments} =
               LeafCertificateMinter.mint(["api.acme.example"], nil, ca.key_pem)
    end
  end

  describe "mint/4 subject normalization" do
    test "lowercases, strips a trailing dot, and de-duplicates", %{ca: ca} do
      assert {:ok, minted} =
               LeafCertificateMinter.mint(
                 ["API.ACME.Example.", "api.acme.example", " www.acme.example "],
                 ca.cert_pem,
                 ca.key_pem
               )

      assert {:ok, meta} =
               ServerCertificateValidation.validate(minted.cert_pem, nil, minted.key_pem)

      assert meta.subjects == ["api.acme.example", "www.acme.example"]
    end
  end

  # ---------------------------------------------------------------------------
  # CA fixtures
  # ---------------------------------------------------------------------------

  # A throwaway self-signed CA. `openssl req -x509` marks it CA:TRUE, which is
  # what `openssl x509 -req -CA` expects when signing the minted leaf.
  defp generate_ca(dir, prefix, days) do
    key_file = Path.join(dir, "#{prefix}-key.pem")
    cert_file = Path.join(dir, "#{prefix}.pem")

    {output, status} =
      System.cmd(
        "openssl",
        [
          "req",
          "-x509",
          "-newkey",
          "rsa:2048",
          "-nodes",
          "-keyout",
          key_file,
          "-out",
          cert_file,
          "-days",
          Integer.to_string(days),
          "-subj",
          "/CN=AlterneraProxy Test CA #{prefix}"
        ],
        stderr_to_stdout: true
      )

    assert status == 0, "openssl CA generation failed: #{output}"

    %{cert_pem: File.read!(cert_file), key_pem: File.read!(key_file)}
  end

  defp encrypt_key(key_pem) do
    dir = Path.join([System.tmp_dir!(), "alternera-minter-test", Ash.UUID.generate()])
    File.mkdir_p!(dir)
    plain = Path.join(dir, "plain.pem")
    File.write!(plain, key_pem)

    {encrypted, 0} =
      System.cmd("openssl", ["pkcs8", "-topk8", "-in", plain, "-passout", "pass:test-passphrase"])

    File.rm_rf!(dir)
    encrypted
  end

  # `openssl` cannot backdate a certificate on 3.3, so the expired CA comes
  # from :public_key instead. Only its validity window is ever read.
  defp expired_ca_pem do
    today = Date.utc_today()

    suite =
      :public_key.pkix_test_data(%{
        root: [
          {:key, {:rsa, 2048, 65_537}},
          {:validity, {Date.to_erl(Date.add(today, -800)), Date.to_erl(Date.add(today, -30))}}
        ],
        peer: [{:key, {:rsa, 2048, 65_537}}]
      })

    suite[:cacerts]
    |> Enum.map(fn der -> {:Certificate, der, :not_encrypted} end)
    |> :public_key.pem_encode()
  end

  defp validity_days(cert_pem) do
    assert {:ok, not_before, not_after} =
             ServerCertificateValidation.certificate_window(cert_pem)

    DateTime.diff(not_after, not_before, :day)
  end
end
