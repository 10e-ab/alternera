defmodule AlterneraProxy.Accounts.SigningSecretCheck do
  @moduledoc """
  Says when `TOKEN_SIGNING_SECRET` is too short to trust.

  Every session, bearer, password-reset and confirmation token is an HS256
  JWT signed with it. Session and bearer tokens must also exist in the
  tokens table, so a forged one is refused anyway; the purpose tokens lean
  on the signature alone. A short secret can be guessed offline from any
  token the installation hands out.

  `config/runtime.exs` refuses an empty secret at boot. A non-empty one
  shorter than `min_bytes/0` is accepted for now, because refusing it would
  stop an installation that runs with one at its next deploy: this module
  logs a warning at boot and raises an installation notification instead,
  and resolves it once the secret is long enough. A later release refuses
  short secrets too.
  """

  require Logger

  alias AlterneraProxy.Monitoring.SystemNotifications

  @min_bytes 32
  @reference_id "system:token_signing_secret:short"

  @doc "The shortest secret not reported."
  @spec min_bytes() :: pos_integer()
  def min_bytes, do: @min_bytes

  @doc "`:ok` for a long enough secret, `{:short, byte_size}` otherwise."
  @spec classify(String.t() | nil) :: :ok | {:short, non_neg_integer()}
  def classify(secret) when is_binary(secret) and byte_size(secret) >= @min_bytes, do: :ok
  def classify(secret) when is_binary(secret), do: {:short, byte_size(secret)}
  def classify(_secret), do: {:short, 0}

  @doc """
  Checks the configured secret, logs and files or resolves the
  installation notification. Run once after boot.
  """
  @spec run(String.t() | nil) :: :ok
  def run(secret \\ Application.get_env(:alternera_proxy, :token_signing_secret)) do
    case classify(secret) do
      :ok ->
        # SystemNotifications logs a failed write itself (`log_failure/3`).
        _ = SystemNotifications.resolve(@reference_id)
        :ok

      {:short, size} ->
        message =
          "TOKEN_SIGNING_SECRET is #{size} bytes. Every sign-in, reset and " <>
            "confirmation token is signed with it, and a short one can be guessed " <>
            "from any token the installation hands out. Set it to at least " <>
            "#{@min_bytes} random bytes (for example `mix phx.gen.secret`); every " <>
            "user signs in again afterwards. A later release refuses a short secret."

        Logger.warning("[SigningSecretCheck] " <> message)

        # As above, a failed write is logged by SystemNotifications.
        _ =
          SystemNotifications.upsert(
            @reference_id,
            :warning,
            "Token signing secret is too short",
            message
          )

        :ok
    end
  end
end
