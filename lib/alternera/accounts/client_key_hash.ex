defmodule Alternera.Accounts.ClientKeyHash do
  @moduledoc """
  The stored form of a client's API key, or of a client ID and secret
  (`Accounts.ClientApiKey`): an HMAC-SHA-256 of the key's SHA-256 (its
  digest) under a key derived from `CLOAK_KEY`, which is not in the database.
  A copy of the database alone therefore does not let anybody try guesses
  against it, which a plain hash of a weak secret would.

  A stored hash is `<key id>:<64 hex digits>`. The key id says which server
  key made it, so that `ClientKeyRekey` finds the ones made under another.
  Rows from before the server key was used hold the digest itself, 64 hex
  digits with no key id.

  `CLOAK_KEY` can be changed (docs/CLOAK_KEY_MIGRATION_RUNBOOK.md). While the
  retired key is configured, a key is looked up under it too
  (`candidates/1`), and each row keeps its digest encrypted
  (`digest_encrypted`, `Alternera.Vault`), from which `ClientKeyRekey` makes
  the hash under the new key without the client's secret.
  """

  alias Alternera.Vault

  @label "alternera client key hash"

  @typedoc "The SHA-256 of a key, 32 bytes."
  @type digest :: <<_::256>>

  @doc "The digest of `text`, a key or the framed text of a pair."
  @spec digest(String.t()) :: digest()
  def digest(text) when is_binary(text), do: :crypto.hash(:sha256, text)

  @doc "The stored form of `digest` under the server key in use."
  @spec stored(digest()) :: String.t()
  def stored(digest), do: stored(digest, hd(keys()))

  defp stored(digest, key),
    do: key_id(key) <> ":" <> hex(:crypto.mac(:hmac, :sha256, key, digest))

  @doc """
  Every form `digest` may be stored in, the one in use first: under each
  configured server key, then the digest itself, for a row that
  `ClientKeyRekey` has not reached.
  """
  @spec candidates(digest()) :: [String.t(), ...]
  def candidates(digest), do: Enum.map(keys(), &stored(digest, &1)) ++ [hex(digest)]

  @doc "What every hash under the server key in use starts with."
  @spec prefix() :: String.t()
  def prefix, do: key_id(hd(keys())) <> ":"

  @doc "`digest` encrypted, for the row's `digest_encrypted`."
  @spec seal(digest()) :: binary()
  def seal(digest), do: Vault.encrypt!(digest)

  @doc """
  The digest of a stored row: read off a hash from before the server key was
  used, else decrypted from `sealed`.
  """
  @spec open(String.t(), binary() | nil) :: {:ok, digest()} | {:error, term()}
  def open(<<hex::binary-size(64)>>, _sealed), do: decode(hex)
  def open(_keyed, nil), do: {:error, :no_digest}

  def open(_keyed, sealed) do
    case Vault.safe_decrypt(sealed) do
      {:ok, <<_::binary-size(32)>> = digest} -> {:ok, digest}
      {:ok, _other} -> {:error, :not_a_digest}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode(hex) do
    with :error <- Base.decode16(hex, case: :lower), do: {:error, :not_a_digest}
  end

  # Derived from the vault's own keys, in its order: the one in use, then the
  # retired one. A release that never changed its key lists it twice.
  defp keys do
    :alternera
    |> Application.fetch_env!(Vault)
    |> Keyword.fetch!(:ciphers)
    |> Enum.map(fn {_name, {_cipher, opts}} ->
      :crypto.mac(:hmac, :sha256, Keyword.fetch!(opts, :key), @label)
    end)
    |> Enum.uniq()
  end

  defp key_id(key), do: :hmac |> :crypto.mac(:sha256, key, "id") |> binary_part(0, 4) |> hex()

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
end
