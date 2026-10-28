defmodule AlterneraProxy.Vault do
  @moduledoc """
  Cloak vault for encrypting sensitive data at rest.

  Uses AES-GCM-256 encryption with a key from the CLOAK_KEY environment variable.

  ## Key Generation

  Generate a new key with:

      32 |> :crypto.strong_rand_bytes() |> Base.encode64()

  Store the result in the CLOAK_KEY environment variable.

  ## Configuration

  The vault is configured in `config/runtime.exs`. In dev/test environments,
  a random key is generated if CLOAK_KEY is not set. In production, CLOAK_KEY
  must be set.
  """

  use Cloak.Vault, otp_app: :alternera_proxy

  @doc """
  Decrypt that surfaces an AES-GCM authentication failure as an error.

  When the configured key differs from the one the ciphertext was encrypted
  under (rotated/regenerated `CLOAK_KEY`), `:crypto`'s AEAD decrypt returns the
  atom `:error` — which Cloak's cipher wraps as `{:ok, :error}`, so `decrypt!/1`
  hands back `:error` as if it were plaintext. Callers that treat that atom as
  a real secret then leak the literal string \"error\" into requests. Always
  prefer this over `decrypt/1`/`decrypt!/1` for stored secrets.
  """
  @spec safe_decrypt(binary()) :: {:ok, binary()} | {:error, term()}
  def safe_decrypt(ciphertext) when is_binary(ciphertext) do
    case decrypt(ciphertext) do
      {:ok, plaintext} when is_binary(plaintext) -> {:ok, plaintext}
      {:ok, :error} -> {:error, :decrypt_failed}
      {:ok, other} -> {:error, {:unexpected_plaintext, other}}
      {:error, reason} -> {:error, reason}
    end
  end
end
