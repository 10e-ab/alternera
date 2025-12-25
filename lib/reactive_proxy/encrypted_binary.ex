defmodule ReactiveProxy.EncryptedBinary do
  @moduledoc """
  Custom Cloak.Ecto type for encrypted binary data using ReactiveProxy.Vault.

  Use this type in Ecto schemas to store encrypted values:

      field :secret_value, ReactiveProxy.EncryptedBinary

  Values are encrypted at rest using AES-GCM-256 and decrypted transparently
  when read from the database.
  """

  use Cloak.Ecto.Binary, vault: ReactiveProxy.Vault
end
