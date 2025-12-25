defmodule ReactiveProxy.Vault do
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

  use Cloak.Vault, otp_app: :reactive_proxy
end
