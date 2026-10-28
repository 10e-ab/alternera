defmodule AlterneraProxy.SSL.CertificateHelperEnvelopeTest do
  @moduledoc """
  Pins the tenant CA key envelope: new keys are written with the Cloak vault,
  and rows still carrying the retired `secret_key_base`-derived envelope keep
  decrypting.

  The malformed-input cases are the point of the file as much as the happy
  path. `decrypt_private_key/2` used to be a bare binary match, so a truncated
  or absent blob raised a `MatchError` on the HTTPS interception path instead
  of reporting a decryptable-key failure.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.SSL.CertificateHelper

  # Not a real key — the envelope is opaque to its contents, and the migration
  # script is the only thing that inspects the plaintext shape.
  @key_pem "-----BEGIN PRIVATE KEY-----\nMIIBOgIBAAJBAK\n-----END PRIVATE KEY-----\n"
  @tenant_id "11111111-1111-1111-1111-111111111111"

  # Reproduces the retired envelope exactly as CertificateHelper used to write
  # it: sha256("<secret_key_base>:<tenant_id>") as the key, then IV ++ tag ++
  # ciphertext. Kept here so the fallback clause stays covered after the
  # writing code is gone.
  defp legacy_encrypt(key_pem, tenant_id) do
    secret_key_base =
      Application.get_env(:alternera_proxy, AlterneraProxyWeb.Endpoint)[:secret_key_base]

    key = :crypto.hash(:sha256, "#{secret_key_base}:#{tenant_id}")
    iv = :crypto.strong_rand_bytes(16)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, key_pem, "", true)

    iv <> tag <> ciphertext
  end

  describe "current envelope" do
    test "round-trips through the Cloak vault" do
      encrypted = CertificateHelper.encrypt_private_key(@key_pem, @tenant_id)

      assert {:ok, @key_pem} = CertificateHelper.decrypt_private_key(encrypted, @tenant_id)
    end

    test "writes a vault ciphertext, not the legacy envelope" do
      assert <<1, _len, "AES.GCM.V", _rest::binary>> =
               CertificateHelper.encrypt_private_key(@key_pem, @tenant_id)
    end

    test "is no longer keyed on the tenant, so any tenant id decrypts it" do
      # The old envelope derived its key from the tenant id. Asserting the new
      # one does not is what makes the unused `tenant_id` argument safe.
      encrypted = CertificateHelper.encrypt_private_key(@key_pem, @tenant_id)

      assert {:ok, @key_pem} =
               CertificateHelper.decrypt_private_key(encrypted, Ecto.UUID.generate())
    end
  end

  describe "legacy envelope" do
    test "still decrypts a row written before the vault migration" do
      encrypted = legacy_encrypt(@key_pem, @tenant_id)

      assert {:ok, @key_pem} = CertificateHelper.decrypt_private_key(encrypted, @tenant_id)
    end

    test "fails cleanly when decrypted under the wrong tenant id" do
      encrypted = legacy_encrypt(@key_pem, @tenant_id)

      assert {:error, :decrypt_failed} =
               CertificateHelper.decrypt_private_key(encrypted, Ecto.UUID.generate())
    end
  end

  describe "malformed input never raises" do
    test "nil key material" do
      assert {:error, :no_key_material} = CertificateHelper.decrypt_private_key(nil, @tenant_id)
    end

    test "a blob too short to carry IV and tag" do
      assert {:error, :malformed_envelope} =
               CertificateHelper.decrypt_private_key(<<0, 1, 2, 3>>, @tenant_id)
    end

    test "a blob with IV and tag but no ciphertext" do
      assert {:error, :malformed_envelope} =
               CertificateHelper.decrypt_private_key(:crypto.strong_rand_bytes(32), @tenant_id)
    end

    test "the placeholder value the test factory stores" do
      # test/support/factory.ex writes Base.encode64("encrypted_key") into
      # ca_key_pem_encrypted. That is neither envelope, and it used to reach the
      # bare binary match.
      assert {:error, :malformed_envelope} =
               CertificateHelper.decrypt_private_key(Base.encode64("encrypted_key"), @tenant_id)
    end

    test "a truncated vault ciphertext" do
      encrypted = CertificateHelper.encrypt_private_key(@key_pem, @tenant_id)
      truncated = binary_part(encrypted, 0, div(byte_size(encrypted), 2))

      assert {:error, _reason} = CertificateHelper.decrypt_private_key(truncated, @tenant_id)
    end
  end
end
