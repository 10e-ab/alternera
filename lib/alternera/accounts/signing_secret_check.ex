defmodule Alternera.Accounts.SigningSecretCheck do
  @moduledoc """
  Says when `TOKEN_SIGNING_SECRET` is too short to trust, or is a
  placeholder from an example file.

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

  A placeholder is another matter: `.env.example` once shipped
  `TOKEN_SIGNING_SECRET=generate_with_mix_phx_gen_secret`, which is exactly
  `min_bytes/0` long and so passed as a good secret, while anyone with the
  repository could sign a password-reset token with it. A value that reads
  as a placeholder (`placeholder?/1`) is published, whatever its length:
  `config/runtime.exs` refuses it at boot in production and treats it as
  unset in development (a key is generated per checkout), with the same
  prefixes as here, and this module reports it as an error should one reach
  a running node all the same.
  """

  require Logger

  alias Alternera.Monitoring.SystemNotifications

  @min_bytes 32
  @reference_id "system:token_signing_secret:short"

  @doc "The shortest secret not reported."
  @spec min_bytes() :: pos_integer()
  def min_bytes, do: @min_bytes

  # Kept in step with `placeholder_secret?` in config/runtime.exs, which
  # cannot call this module: a release's config provider runs before the
  # application's modules are loadable.
  @placeholder_prefixes ["generate_with", "change_me", "changeme", "your_secret", "replace_me"]

  @doc "The prefixes, compared without case, that mark a value as a placeholder."
  @spec placeholder_prefixes() :: [String.t()]
  def placeholder_prefixes, do: @placeholder_prefixes

  @doc """
  Whether `secret` is a placeholder from an example file rather than a
  secret: a value anyone with the repository or its documentation knows.
  """
  @spec placeholder?(term()) :: boolean()
  def placeholder?(secret) when is_binary(secret) do
    String.starts_with?(String.downcase(String.trim(secret)), @placeholder_prefixes)
  end

  def placeholder?(_secret), do: false

  @doc """
  `:ok` for a long enough secret, `:placeholder` for an example file's
  placeholder of any length, `{:short, byte_size}` otherwise.
  """
  @spec classify(String.t() | nil) :: :ok | :placeholder | {:short, non_neg_integer()}
  def classify(secret) when is_binary(secret) do
    cond do
      placeholder?(secret) -> :placeholder
      byte_size(secret) >= @min_bytes -> :ok
      true -> {:short, byte_size(secret)}
    end
  end

  def classify(_secret), do: {:short, 0}

  @doc """
  Checks the configured secret, logs and files or resolves the
  installation notification. Run once after boot.
  """
  @spec run(String.t() | nil) :: :ok
  def run(secret \\ Application.get_env(:alternera, :token_signing_secret)) do
    case classify(secret) do
      :ok ->
        # SystemNotifications logs a failed write itself (`log_failure/3`).
        _ = SystemNotifications.resolve(@reference_id)
        :ok

      :placeholder ->
        message =
          "TOKEN_SIGNING_SECRET is a placeholder from an example file, not a " <>
            "secret: anyone can sign a password-reset or confirmation token " <>
            "with it. Set it to at least #{@min_bytes} random bytes (for example " <>
            "`mix phx.gen.secret`) and restart; every user signs in again afterwards."

        Logger.error("[SigningSecretCheck] " <> message)

        # As above, a failed write is logged by SystemNotifications.
        _ =
          SystemNotifications.upsert(
            @reference_id,
            :error,
            "Token signing secret is a published placeholder",
            message
          )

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
