defmodule Alternera.Email do
  @moduledoc """
  The one place outbound mail is actually sent from.

  Every sender (`Alternera.Accounts.User.Senders.*`) and any future
  caller goes through `deliver/1` rather than `Alternera.Mailer`
  directly — this is what makes `Alternera.SystemSettings.email_enabled?/0`
  a real gate (a disabled installation sends nothing, full stop) and what
  builds the SMTP adapter config from the stored settings instead of from
  environment variables. There is no environment-variable fallback: an
  installation with no saved email settings, or with email switched off, or
  without the `:multi_user` licence feature, sends no mail at all.

  Every mail is marked as automatic (`Auto-Submitted: auto-generated`), so a
  mailbox that answers by itself does not answer it.

  ## Two SMTP authentication modes

  `SystemSettings.email/0`'s `:auth` field picks between:

    * `:password` — plain SMTP AUTH with `:username`/`:password`. A blank
      `:username` means an unauthenticated relay and no AUTH is attempted;
      a username with no stored password fails closed with
      `{:error, :smtp_password_missing}` rather than offering `AUTH` with
      an empty password. That check lives here for the same reason the
      OAuth2 one below does: "is a password currently stored" is a question
      the settings changeset cannot answer (blank KEEPS the stored value),
      but a delivery attempt can just ask `SystemSettings.email/0`.
    * `:oauth2_client_credentials` — `Alternera.Email.OAuthToken` fetches
      an access token from `:oauth_token_url` (client-credentials grant) and
      it is sent as the SMTP password via AUTH XOAUTH2. `gen_smtp`
      (`gen_smtp_client:do_AUTH_each/5`) implements XOAUTH2 itself — it
      base64-encodes `user=<username>^Aauth=Bearer <token>^A^A` — so from
      this module's point of view OAuth2 delivery is identical to password
      delivery except for WHERE the "password" comes from. `:username` is
      still required (it names the mailbox XOAUTH2 authenticates as).

      `gen_smtp`'s mechanism preference is fixed — CRAM-MD5, LOGIN, PLAIN,
      XOAUTH2, intersected with what the server advertises — so a server
      that still advertises LOGIN gets one failed `AUTH LOGIN` attempt with
      the token as the "password" before XOAUTH2 is tried and succeeds. This
      is harmless (the failed attempt is local to the SMTP session, not
      reported anywhere) and not something this module can influence.

      A missing client secret fails closed with
      `{:error, :oauth_client_secret_missing}` — checked here, not at the
      settings-changeset level, because "keep the current secret on blank"
      (`Alternera.Accounts.Changes.SetEncryptedSecret`) means a changeset
      cannot tell "no secret was ever stored" from "this call did not touch
      the secret", but a delivery attempt can just ask
      `SystemSettings.email/0` what is actually stored right now.

      On an SMTP AUTH failure with the cached token (`gen_smtp` reports this
      as a `permanent_failure` whose reason is the atom `:auth_failed`,
      nested at least one level deep in the tuple `Swoosh.Adapters.SMTP`
      returns — matched structurally by `auth_failure?/1` rather than by one
      exact shape, since exactly how deep depends on retry/host-list
      bookkeeping this module does not control), the cached token is
      invalidated and delivery is retried EXACTLY ONCE with a fresh one —
      the common case a token was revoked or the client secret rotated
      without saving a fresh token first. A second auth failure is reported
      as-is, not retried again.

  ## TLS

  `tls_options` (STARTTLS, the default) or `sockopts` (implicit TLS,
  `ssl: true`) is set to verify the relay's certificate against the OS trust
  store — which key `gen_smtp` reads depends on which of those two TLS modes
  is in play (`deps/gen_smtp` dials with `ssl:connect/3` using `sockopts` for
  implicit TLS and negotiates STARTTLS using `tls_options` otherwise;
  `Swoosh.Adapters.SMTP`'s own moduledoc documents the same split). Without
  this, OTP performs no certificate path validation at all for either mode.
  `:public_key.cacerts_get/0` can raise when the OS trust store cannot be
  loaded; that is caught and logged, and delivery proceeds WITHOUT
  certificate verification rather than failing outright — a misconfigured
  or minimal OTP install should not silently stop this installation from
  ever sending mail, but the log line calls out exactly what happened.

  ## Test seams

  In the test environment, `config :alternera, :email_delivery,
  :configured_mailer` (set in `config/test.exs`) skips building a per-call
  SMTP config entirely and calls `Alternera.Mailer.deliver/1` with no
  override, so the suite's `Swoosh.Adapters.Test` adapter (configured on
  `Alternera.Mailer` itself) keeps receiving mail the normal way — this
  is what every sender test and `EmailTest` itself relies on.

  For tests that need to see the actual per-call SMTP config this module
  builds (e.g. that the OAuth2 token landed in `:password`), `config
  :alternera, :email_deliverer` substitutes a module implementing a
  `deliver/2` callback for `Alternera.Mailer.deliver/2` in the
  NON-`:configured_mailer` branch only — global app env, not process-scoped,
  same reasoning and same "only safe in `async: false` modules" caveat as
  `Alternera.Proxy.InternalHttpClient`'s seam.
  """

  require Logger

  alias Alternera.Email.OAuthToken
  alias Alternera.Mailer
  alias Alternera.SystemSettings

  @doc """
  Deliver `email`. Returns `{:error, :email_disabled}` (logged) without
  attempting delivery when `SystemSettings.email_enabled?/0` is false —
  disabled or unlicensed installations never reach the network for this.

  Other possible error shapes (all logged, in every case with secrets
  redacted from the log line):

    * `{:error, :smtp_relay_missing}` — no SMTP relay (host) is configured.
    * `{:error, :smtp_password_missing}` — `:auth` is `:password` and a
      `:username` is set, but no password is stored.
    * `{:error, :oauth_client_secret_missing}` — `:auth` is
      `:oauth2_client_credentials` but no client secret is stored.
    * `{:error, {:oauth_token, reason}}` — could not obtain an access token;
      `reason` is whatever `Alternera.Email.OAuthToken.fetch/1` returned.
    * `{:error, reason}` — the SMTP send itself failed (`reason` is
      whatever `Swoosh.Adapters.SMTP`/`gen_smtp` returned, e.g. a
      `{:permanent_failure, host, message}`-shaped tuple).

  Otherwise delegates to `Alternera.Mailer.deliver/2` with a per-call
  SMTP config built from the stored settings (or, in test,
  `Mailer.deliver/1` with no override — see the moduledoc).
  """
  @spec deliver(Swoosh.Email.t()) :: {:ok, term()} | {:error, term()}
  def deliver(%Swoosh.Email{} = email) do
    # One settings read for the whole send: `SystemSettings.email/0` does not
    # cache and decrypts both secrets on every call, so the gate is asked of
    # settings already in hand rather than read again.
    deliver(email, SystemSettings.email())
  end

  @doc """
  `deliver/1` with the settings the caller already read
  (`SystemSettings.email/0`), so a sender that asked `email_enabled?/1` and
  `sender/1` of them sends on that same read instead of reading again.
  """
  @spec deliver(Swoosh.Email.t(), SystemSettings.email_settings()) ::
          {:ok, term()} | {:error, term()}
  def deliver(%Swoosh.Email{} = email, settings) when is_map(settings) do
    if SystemSettings.email_enabled?(settings) do
      {result, extra_secrets} = email |> automatic() |> attempt_deliver(settings)

      log_if_failed(email, result, [
        settings.password,
        settings.oauth_client_secret | extra_secrets
      ])

      result
    else
      Logger.warning(
        "[Email] delivery skipped (subject #{inspect(email.subject)}): email is disabled for this installation"
      )

      {:error, :email_disabled}
    end
  end

  @doc """
  Deliver `email`, or raise if it could not be sent.

  What each `AshAuthentication.Sender` on a critical path (a confirmation
  link, a password reset) wants: the failure has to reach the caller, since
  an action that reports success for a mail nobody received leaves the user
  waiting for a link that will never arrive. `description` names the mail in
  both the log line and the exception — it is the ONE thing that differed
  between the three senders' hand-rolled copies of this block, so it is the
  only parameter.

  The exception is `Alternera.Email.DeliveryError`, which survives
  Ash's wrapping of a raise inside an action as a struct a caller can match.

  Returns whatever `deliver/1` returned on success. A best-effort send (one
  that must not take its caller down — see
  `Alternera.Accounts.User.Senders.SendEmailChangeConfirmationEmail.warn_previous_address/3`)
  calls `deliver/1` and handles the error itself instead.
  """
  @spec deliver!(Swoosh.Email.t(), String.t()) :: term()
  def deliver!(%Swoosh.Email{} = email, description) when is_binary(description),
    do: deliver!(email, description, SystemSettings.email())

  @doc "`deliver!/2` on settings already in hand — see `deliver/2`."
  @spec deliver!(Swoosh.Email.t(), String.t(), SystemSettings.email_settings()) :: term()
  def deliver!(%Swoosh.Email{} = email, description, settings)
      when is_binary(description) and is_map(settings) do
    case deliver(email, settings) do
      {:ok, result} ->
        result

      {:error, reason} ->
        # `deliver/1` has already logged the failure with the secrets
        # redacted; this line adds WHICH mail it was.
        Logger.error("[Email] failed to send #{description}: #{inspect(reason)}")
        raise Alternera.Email.DeliveryError, description: description, reason: reason
    end
  end

  @doc "The `{name, address}` outbound mail is sent from, per the stored settings."
  @spec sender() :: {String.t(), String.t() | nil}
  def sender, do: sender(SystemSettings.email())

  @doc "The same, read off settings already in hand — see `deliver/1`."
  @spec sender(SystemSettings.email_settings()) :: {String.t(), String.t() | nil}
  def sender(settings) when is_map(settings),
    do: {settings.sender_name, settings.sender_address}

  @doc """
  Send a short test email to `to_address`, using the stored settings as-is
  (including whatever `sender/0` currently reports). Returns
  `{:error, :email_disabled}` without building a message at all when email is
  disabled — a disabled installation may have no sender address configured,
  which `Swoosh.Email.from/2` would reject outright. Otherwise returns
  `deliver/1`'s result; a delivery failure is logged there.
  """
  @spec send_test(String.t()) :: {:ok, term()} | {:error, term()}
  def send_test(to_address) when is_binary(to_address) do
    settings = SystemSettings.email()

    if SystemSettings.email_enabled?(settings) do
      {name, address} = sender(settings)

      email =
        Swoosh.Email.new()
        |> Swoosh.Email.from({name, address})
        |> Swoosh.Email.to(to_address)
        |> Swoosh.Email.subject("Alternera test email")
        |> Swoosh.Email.html_body(
          "<p>This is a test email from Alternera, confirming your SMTP settings work.</p>"
        )

      deliver(email)
    else
      Logger.warning("[Email] test email skipped: email is disabled for this installation")
      {:error, :email_disabled}
    end
  end

  ## ── delivery, by auth mode ─────────────────────────────────────────────

  defp attempt_deliver(email, %{auth: :password} = settings) do
    if authenticating?(settings) and blank?(settings.password) do
      {{:error, :smtp_password_missing}, []}
    else
      {send_via_mailer(email, password_delivery_config(settings)), []}
    end
  end

  defp attempt_deliver(email, %{auth: :oauth2_client_credentials} = settings) do
    if blank?(settings.oauth_client_secret) do
      {{:error, :oauth_client_secret_missing}, []}
    else
      deliver_with_oauth(email, settings)
    end
  end

  defp deliver_with_oauth(email, settings) do
    case fetch_oauth_token(settings) do
      {:ok, token} ->
        result = send_via_mailer(email, oauth_delivery_config(settings, token))
        retry_once_on_auth_failure(result, email, settings, [token])

      {:error, _reason} = error ->
        {error, []}
    end
  end

  defp retry_once_on_auth_failure({:error, reason} = result, email, settings, secrets_so_far) do
    if auth_failure?(reason) do
      Logger.warning(
        "[Email] SMTP AUTH failed (subject #{inspect(email.subject)}) with the cached OAuth2 " <>
          "token; invalidating it and retrying once with a fresh one"
      )

      OAuthToken.invalidate()

      case fetch_oauth_token(settings) do
        {:ok, fresh_token} ->
          {send_via_mailer(email, oauth_delivery_config(settings, fresh_token)),
           [fresh_token | secrets_so_far]}

        {:error, _reason} = error ->
          {error, secrets_so_far}
      end
    else
      {result, secrets_so_far}
    end
  end

  defp retry_once_on_auth_failure(result, _email, _settings, secrets_so_far),
    do: {result, secrets_so_far}

  defp fetch_oauth_token(settings) do
    token_settings =
      Map.take(settings, [:oauth_token_url, :oauth_client_id, :oauth_scope, :oauth_client_secret])

    case OAuthToken.fetch(token_settings) do
      {:ok, token} ->
        {:ok, token}

      {:error, reason} ->
        Logger.error("[Email] failed to obtain an OAuth2 access token: #{inspect(reason)}")
        {:error, {:oauth_token, reason}}
    end
  end

  # `gen_smtp`'s auth failure is a `permanent_failure` whose reason is the
  # atom `:auth_failed`, nested inside whatever `Swoosh.Adapters.SMTP`
  # returns (e.g. `{:no_more_hosts, {:permanent_failure, host, :auth_failed}}`)
  # — matched structurally rather than by one exact shape, since exactly how
  # deep it nests depends on gen_smtp's own retry/host-list bookkeeping.
  defp auth_failure?(term) when is_tuple(term) do
    term |> Tuple.to_list() |> Enum.any?(&auth_failure?/1)
  end

  defp auth_failure?(:auth_failed), do: true
  defp auth_failure?(_other), do: false

  ## ── SMTP delivery config ───────────────────────────────────────────────

  # A blank username means an unauthenticated relay: `auth: :never`, and no
  # password is wanted. A username means SMTP AUTH will be attempted, which
  # is what makes a missing password a failure rather than a no-op.
  defp authenticating?(settings), do: not blank?(settings.username)

  defp password_delivery_config(settings) do
    base_delivery_config(
      settings,
      settings.password,
      if(authenticating?(settings), do: :always, else: :never)
    )
  end

  defp oauth_delivery_config(settings, token) do
    base_delivery_config(settings, token, :always)
  end

  defp base_delivery_config(settings, password, auth) do
    base =
      [
        adapter: Swoosh.Adapters.SMTP,
        relay: settings.relay,
        port: settings.port,
        ssl: settings.ssl,
        tls: settings.tls,
        auth: auth,
        retries: 1,
        no_mx_lookups: false
      ]
      # `Swoosh.Adapters.SMTP.enforce_type!/2` rejects a non-binary
      # `:username`/`:password` outright — a `nil` value would crash the
      # whole delivery instead of simply failing auth, so an unset one is
      # left out of the config rather than passed through as `nil`.
      |> maybe_put(:username, settings.username)
      |> maybe_put(:password, password)

    case tls_verification_options(settings.relay) do
      nil -> base
      tls_opts -> Keyword.put(base, tls_option_key(settings.ssl), tls_opts)
    end
  end

  defp maybe_put(config, _key, nil), do: config
  defp maybe_put(config, key, value), do: Keyword.put(config, key, value)

  # Implicit TLS (`ssl: true`, typically port 465) reads `sockopts`; STARTTLS
  # (`tls: :always`/`:if_available`, the default) reads `tls_options` — see
  # the moduledoc.
  defp tls_option_key(true), do: :sockopts
  defp tls_option_key(false), do: :tls_options

  defp tls_verification_options(relay) when is_binary(relay) and relay != "" do
    case os_trust_store(relay) do
      {:ok, cacerts} ->
        [
          verify: :verify_peer,
          cacerts: cacerts,
          server_name_indication: String.to_charlist(relay),
          depth: 99,
          customize_hostname_check: [
            match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
          ]
        ]

      :error ->
        nil
    end
  end

  # No relay to verify against, and nothing to say: `deliver_via_mailer/2`
  # refuses the send by name. Silent so a configured-mailer installation,
  # which never uses this config, logs nothing.
  defp tls_verification_options(_relay), do: nil

  # The rescue covers the trust-store read ALONE. It used to wrap the whole
  # option list, so any error in building it — a `nil` relay reaching
  # `String.to_charlist/1` — was reported as a missing trust store and
  # quietly turned verification off.
  defp os_trust_store(relay) do
    {:ok, :public_key.cacerts_get()}
  rescue
    error ->
      Logger.error(
        "[Email] could not load the OS trust store for SMTP TLS certificate verification " <>
          "(#{inspect(error)}); connecting to #{relay} WITHOUT certificate verification"
      )

      :error
  end

  # Every mail from here is sent by the product and not by a person: said so
  # (RFC 3834), an out-of-office or a ticket system does not answer it.
  defp automatic(email) do
    email
    |> Swoosh.Email.header("Auto-Submitted", "auto-generated")
    |> Swoosh.Email.header("X-Auto-Response-Suppress", "OOF, AutoReply")
  end

  ## ── mailer dispatch (with test seams — see moduledoc) ─────────────────

  defp send_via_mailer(email, config) do
    if Application.get_env(:alternera, :email_delivery) == :configured_mailer do
      Mailer.deliver(email)
    else
      deliver_via_mailer(email, config)
    end
  end

  defp deliver_via_mailer(email, config) do
    # Without a relay there is nowhere to send. gen_smtp would fail on its
    # own, but only after the config build asked for TLS options for a host
    # of `nil`, whose crash the trust-store rescue reported as a certificate
    # problem; this names the real setting instead.
    if blank?(config[:relay]) do
      {:error, :smtp_relay_missing}
    else
      case Application.get_env(:alternera, :email_deliverer) do
        nil -> Mailer.deliver(email, config)
        module -> module.deliver(email, config)
      end
    end
  end

  ## ── logging (never the secrets) ────────────────────────────────────────

  defp log_if_failed(_email, {:ok, _}, _secrets), do: :ok

  defp log_if_failed(email, {:error, reason}, secrets) do
    Logger.error(
      "[Email] delivery failed (subject #{inspect(email.subject)}): " <>
        redact(inspect(reason), secrets)
    )
  end

  defp redact(text, secrets) do
    secrets
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.reduce(text, fn secret, acc -> String.replace(acc, secret, "[REDACTED]") end)
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
end
