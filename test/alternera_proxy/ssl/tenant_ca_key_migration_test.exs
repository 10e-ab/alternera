defmodule AlterneraProxy.SSL.TenantCaKeyMigrationTest do
  @moduledoc """
  Covers the two things that decide whether recovery is safe: the path the
  module looks for materialised plaintext in, and the modulus check that has to
  refuse a key belonging to a different CA.

  The path test matters because `CertificateManager`'s own helper is private and
  appends a `domains` segment for leaf certificates — reusing it would look in
  the wrong directory, and the mistake would surface as "unrecoverable" on an
  instance whose keys are sitting right there.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.SSL.CertificateHelper
  alias AlterneraProxy.SSL.TenantCaKeyMigration, as: Migration

  @tenant_id "11111111-1111-1111-1111-111111111111"
  @cert_id "22222222-2222-2222-2222-222222222222"

  # Two unrelated CAs, generated once for the whole module: one to prove a key
  # and its own certificate agree, the other to prove the check actually
  # refuses a key from a different CA. `setup_all` cannot live inside a
  # `describe` block, so it sits here and the path tests simply ignore it.
  setup_all do
    {:ok, a} = CertificateHelper.generate_ca_certificate(%{organization: "A", key_size: 2048})
    {:ok, b} = CertificateHelper.generate_ca_certificate(%{organization: "B", key_size: 2048})

    %{a: a, b: b}
  end

  describe "ca_key_path/2" do
    # Both tests set `:storage_paths` rather than reading whatever is ambient:
    # config/runtime.exs overlays that key from CA_CERT_FILE, SSL_CERTS_DIR and
    # friends in EVERY environment, :test included. A shell that exports them —
    # the one the dev server runs in, typically — would otherwise make the
    # default-path test assert against the developer's own data directory.
    setup do
      original = Application.get_env(:alternera_proxy, :storage_paths, [])
      on_exit(fn -> Application.put_env(:alternera_proxy, :storage_paths, original) end)

      :ok
    end

    test "defaults to priv/ssl and carries no domains segment" do
      Application.put_env(:alternera_proxy, :storage_paths, [])

      path = Migration.ca_key_path(@tenant_id, @cert_id)

      assert path ==
               "priv/ssl/tenants/#{@tenant_id}/certificates/cert-#{@cert_id}/ca-key.pem"

      refute path =~ "domains"
    end

    test "honours a relocated :storage_paths" do
      Application.put_env(:alternera_proxy, :storage_paths,
        ca_cert_file: "/var/lib/rp/tls/ca-cert.pem"
      )

      assert Migration.ca_key_path(@tenant_id, @cert_id) ==
               "/var/lib/rp/tls/tenants/#{@tenant_id}/certificates/cert-#{@cert_id}/ca-key.pem"
    end
  end

  describe "modulus verification" do
    test "a key and its own certificate agree", %{a: a} do
      assert Migration.modulus_from_key(a.key_pem) == Migration.modulus_from_cert(a.cert_pem)
    end

    test "a key and a different CA's certificate disagree", %{a: a, b: b} do
      refute Migration.modulus_from_key(a.key_pem) == Migration.modulus_from_cert(b.cert_pem)
    end

    test "garbage raises rather than returning a wrong answer" do
      assert_raise MatchError, fn -> Migration.modulus_from_key("not a pem") end
      assert_raise MatchError, fn -> Migration.modulus_from_cert("not a pem") end
    end
  end

  describe "cipher_tag/1" do
    test "recognises a vault ciphertext" do
      assert Migration.cipher_tag(AlterneraProxy.Vault.encrypt!("x")) == "AES.GCM.V2"
    end

    test "does not raise on a blob shorter than the tag header" do
      assert Migration.cipher_tag(<<1, 2, 3>>) == "<too short>"
    end
  end
end
