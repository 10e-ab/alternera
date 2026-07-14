defmodule ReactiveProxy.VaultTest do
  @moduledoc """
  `Vault.safe_decrypt/1` — the wrong-key failure mode.

  Cloak's AES-GCM cipher wraps `:crypto`'s AEAD authentication failure as
  `{:ok, :error}`, so `decrypt!/1` returns the ATOM `:error` as if it were
  plaintext when the configured key differs from the one the ciphertext was
  encrypted under (a rotated/regenerated CLOAK_KEY). That atom once leaked into
  a token request as the literal form value `client_secret=error`.
  `safe_decrypt/1` must surface it as `{:error, :decrypt_failed}` instead.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Vault

  test "round-trips a value encrypted under the configured key" do
    ciphertext = Vault.encrypt!("s3cret")

    assert {:ok, "s3cret"} = Vault.safe_decrypt(ciphertext)
  end

  test "ciphertext under a DIFFERENT key fails as :decrypt_failed, never the :error atom" do
    # Same cipher tag as the vault config, different key — exactly what stored
    # secrets look like after the encryption key changes.
    {:ok, foreign_ciphertext} =
      Cloak.Ciphers.AES.GCM.encrypt("s3cret",
        tag: "AES.GCM.V1",
        key: :crypto.strong_rand_bytes(32),
        iv_length: 12
      )

    assert {:error, :decrypt_failed} = Vault.safe_decrypt(foreign_ciphertext)
  end

  test "ciphertext with an unknown cipher tag returns an error tuple" do
    {:ok, foreign_ciphertext} =
      Cloak.Ciphers.AES.GCM.encrypt("s3cret",
        tag: "AES.GCM.OTHER",
        key: :crypto.strong_rand_bytes(32),
        iv_length: 12
      )

    assert {:error, %Cloak.MissingCipher{}} = Vault.safe_decrypt(foreign_ciphertext)
  end
end
