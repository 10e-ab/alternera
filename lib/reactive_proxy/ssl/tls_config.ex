defmodule ReactiveProxy.SSL.TLSConfig do
  @moduledoc """
  TLS configuration module inspired by mitmproxy's approach.
  Provides robust cipher suite and protocol configuration for compatibility.
  """

  require Logger

  # Get TLS config from application config
  defp tls_config do
    Application.get_env(:reactive_proxy, :tls, [])
  end

  defp tls_log_level do
    Keyword.get(tls_config(), :log_level, :warning)
  end

  defp tls_log_alert do
    Keyword.get(tls_config(), :log_alert, false)
  end

  # mitmproxy's default cipher list for maximum compatibility
  # Source: https://github.com/mitmproxy/mitmproxy/blob/main/mitmproxy/net/tls.py
  # Removed unused @default_ciphers - using Erlang defaults
  _unused_default_ciphers = [
    # TLS 1.3 ciphers (handled separately by OpenSSL)
    # These are automatically included when TLS 1.3 is enabled

    # TLS 1.2 ECDHE ciphers (preferred)
    "ECDHE-ECDSA-AES256-GCM-SHA384",
    "ECDHE-RSA-AES256-GCM-SHA384",
    "ECDHE-ECDSA-CHACHA20-POLY1305",
    "ECDHE-RSA-CHACHA20-POLY1305",
    "ECDHE-ECDSA-AES128-GCM-SHA256",
    "ECDHE-RSA-AES128-GCM-SHA256",
    "ECDHE-ECDSA-AES256-SHA384",
    "ECDHE-RSA-AES256-SHA384",
    "ECDHE-ECDSA-AES128-SHA256",
    "ECDHE-RSA-AES128-SHA256",

    # DHE ciphers (fallback)
    "DHE-RSA-AES256-GCM-SHA384",
    "DHE-RSA-AES128-GCM-SHA256",
    "DHE-RSA-AES256-SHA256",
    "DHE-RSA-AES128-SHA256",

    # Non-PFS ciphers (compatibility fallback)
    "AES256-GCM-SHA384",
    "AES128-GCM-SHA256",
    "AES256-SHA256",
    "AES128-SHA256",
    "AES256-SHA",
    "AES128-SHA"
  ]

  # RFC 4492 static-ECDH: the certificate's key IS the key-agreement key.
  @static_ecdh_key_exchanges [:ecdh_ecdsa, :ecdh_rsa]

  @doc """
  The cipher suites our TLS listeners (secure ingress, reverse listener)
  offer: OTP's defaults for TLS 1.3 + 1.2, minus the four **static ECDH**
  suites (`TLS_ECDH_ECDSA_*`, `TLS_ECDH_RSA_*`).

  Static ECDH does key agreement with the certificate's own key, which (a)
  has no forward secrecy and (b) requires `keyUsage: keyAgreement` on the
  certificate. Public-CA EC certificates (Let's Encrypt, for one) carry
  `keyUsage: digitalSignature` only, so negotiating one of those suites
  uses the certificate contrary to its own extension — testssl grades that
  `cert_keyUsage: HIGH` (CONFORMANCE_FINDINGS.md F27). An RSA certificate
  never reached those suites, which is why this was invisible until an EC
  certificate was served. Everything else in the default list (all AEAD,
  all ECDHE/DHE) stays exactly as OTP orders it.
  """
  @spec server_cipher_suites() :: [:ssl.erl_cipher_suite()]
  def server_cipher_suites do
    :ssl.cipher_suites(:default, :"tlsv1.3")
    |> Enum.reject(&(&1.key_exchange in @static_ecdh_key_exchanges))
  end

  # Belt and braces, and known to be a no-op today: on OTP 29 the TLS 1.3
  # *default* list already excludes both SHA-1 schemes — they survive only in
  # `:ssl.signature_algs(:all, _)`. It stays because RFC 8446 still lists them
  # as permitted legacy schemes, so the day OTP moves them back into its
  # default set is the day F34 returns without a line of our code changing.
  @sha1_signature_schemes [:rsa_pkcs1_sha1, :ecdsa_sha1]

  @doc """
  The signature schemes our TLS listeners accept for handshake signatures:
  OTP's TLS 1.3 defaults, minus the SHA-1 legacy schemes should OTP ever put
  them back there.

  **What fixes F34 is pinning the option at all — not the subtraction.**
  Leaving `signature_algs` unset does NOT get you
  `:ssl.signature_algs(:default, _)`: OTP's unset default is the wider `:all`
  list, which still carries `rsa_pkcs1_sha1`, `ecdsa_sha1`, `{:sha224, :rsa}`
  and `{:sha224, :ecdsa}`. So a TLS 1.2 client whose `signature_algorithms`
  extension offers nothing better gets a ServerKeyExchange signed with
  `RSA+SHA1`. Measured on the wire against a SHA-1-signed chain, OTP 29
  (CONFORMANCE_FINDINGS.md F34, `testssl-reverse` `fs/FS_TLS12_sig_algs`):

      signature_algs unset              -> {:signed_with, :rsa_pkcs1_sha1}
      signature_algs = the 1.3 default  -> {:alert, 2, 71}  # insufficient_security

  Both rows are the same code path; only the option differs. Do not "simplify"
  this to the unset default on the grounds that the subtraction is a no-op —
  the subtraction is, the pin is not.

  The TLS **1.3** default list is the right base even for TLS 1.2: it
  carries `rsa_pkcs1_sha256/384/512` and the ECDSA/EdDSA schemes, and OTP
  maps them onto TLS 1.2's hash/sign pairs. Pinning the TLS **1.2** default
  list instead is the trap this replaced — it has no TLS 1.3 scheme at all,
  so every ECDSA/Ed25519 certificate fails over TLS 1.3.

  It does NOT cover a TLS 1.2 client that omits `signature_algorithms`
  entirely: RFC 5246 §7.4.1.4.1 makes `{sha1, rsa}` the mandated default
  there, and OTP applies it below the option layer.
  """
  @spec server_signature_algs() :: [atom() | {atom(), atom()}]
  def server_signature_algs do
    :ssl.signature_algs(:default, :"tlsv1.3") -- @sha1_signature_schemes
  end

  @doc """
  The signature schemes our TLS listeners accept **in certificates** — OTP's
  full list, SHA-1 included.

  `signature_algs` alone would cover certificates too (RFC 8446: with no
  `signature_algorithms_cert`, `signature_algorithms` applies to both), so
  pinning it without this would silently start refusing SHA-1-signed client
  certificates and CA chains that worked yesterday. What F34 is about is the
  signature WE produce in the handshake, not what a peer's certificate was
  signed with years ago.

  ⚠️ Whether the two are separated depends on the OTP release. Before OTP
  29.1.1 whatever was in this list could also be chosen as the handshake
  signature, so a door that set it could still be walked down by a client
  that narrowed its offer. Measured against a SHA-1-signed chain, with the
  legacy-only offer `testssl.sh` ends its walk on:

                                         before 29.1.1                    OTP 29.1.1
      reverse door (this option unset)   {:alert, 2, 71}                  {:alert, 2, 71}
      ingress door (this option set)     {:signed_with, {:sha224, :rsa}}  {:alert, 2, 71}

  On OTP 29.1.1 the handshake signature comes from `signature_algs` alone,
  so F34 is closed at both doors while SHA-1-signed client certificates
  still authenticate at the ingress. Nothing in OTP's documentation promises
  the separation, which is why `secure_ingress_tls_accept_test.exs` asserts
  the measured outcome. Only the secure ingress sets this option; the
  reverse listener requests no client certificate and leaves it unset.
  """
  @spec server_signature_algs_cert() :: [atom() | {atom(), atom()}]
  def server_signature_algs_cert do
    :ssl.signature_algs(:all, :"tlsv1.3")
  end

  @doc """
  Get SSL options for server-side TLS (accepting client connections)
  """
  def get_server_ssl_options(cert_file, key_file, _hostname \\ nil) do
    # Simplified, more compatible SSL options
    base_opts = [
      certfile: cert_file,
      keyfile: key_file,

      # TLS 1.3 for faster handshakes (1-RTT vs 2-RTT), with 1.2 fallback
      versions: [:"tlsv1.3", :"tlsv1.2"],

      # Don't specify ciphers - let Erlang use defaults
      # ciphers: get_cipher_list(hostname),

      # Security options
      verify: :verify_none,
      fail_if_no_peer_cert: false,

      # Performance options
      reuse_sessions: true,
      secure_renegotiate: true,
      # TLS 1.3 session tickets disabled - not supported for TCP->SSL upgrades
      # (session ticket workers require ssl:listen/2, not ssl:handshake/3)
      # TLS 1.3 still benefits from 1-RTT handshake (vs TLS 1.2's 2-RTT)
      session_tickets: :disabled,

      # Mode options
      mode: :binary,
      active: false,
      packet: :raw,

      # Logging options - configured via :reactive_proxy, :tls config
      log_level: tls_log_level(),
      log_alert: tls_log_alert()
    ]

    # For now, don't add hostname-specific options to avoid complications
    base_opts
  end

  @doc """
  Get SSL options for client-side TLS (connecting to upstream servers)
  """
  def get_client_ssl_options(hostname) do
    [
      # Support both TLS 1.2 and 1.3 for upstream
      versions: [:"tlsv1.3", :"tlsv1.2"],

      # Don't specify ciphers - use defaults

      # Don't verify certificates (MITM proxy behavior)
      verify: :verify_none,

      # SNI
      server_name_indication: String.to_charlist(hostname),

      # Performance: Session resumption
      reuse_sessions: true,
      # TLS 1.3: Use session tickets for faster reconnects
      session_tickets: :auto,

      # Mode
      mode: :binary,
      active: false,

      # Logging options - configured via :reactive_proxy, :tls config
      log_level: tls_log_level(),
      log_alert: tls_log_alert()
    ]
  end

  # Removed unused get_supported_versions function

  # Removed unused get_cipher_list function

  # Removed unused format_cipher_list function

  # Removed unused get_sni_hosts function

  # Removed unused get_dh_params function

  # Removed unused add_hostname_options function

  @doc """
  Log TLS handshake details for debugging
  """
  def log_handshake_info(socket, hostname) do
    case :ssl.connection_information(socket) do
      {:ok, info} ->
        Logger.debug("""
        TLS Handshake Success for #{hostname}:
          Protocol: #{inspect(info[:protocol])}
          Cipher: #{inspect(info[:cipher_suite])}
          SNI: #{inspect(info[:sni_hostname])}
        """)

      {:error, reason} ->
        Logger.warning("Could not get TLS info for #{hostname}: #{inspect(reason)}")
    end
  end

  @doc """
  Handle TLS alerts and errors
  """
  def handle_tls_error({:tls_alert, {:fatal, :decrypt_error}}, hostname) do
    Logger.error("""
    TLS Decrypt Error for #{hostname}!
    This usually means:
    1. Certificate validation failed
    2. Cipher suite mismatch
    3. Protocol version incompatibility

    Try: Clearing browser cache and restarting
    """)
  end

  def handle_tls_error({:tls_alert, {level, description}}, hostname) do
    Logger.warning("TLS Alert for #{hostname}: #{level} - #{description}")
  end

  def handle_tls_error(error, hostname) do
    Logger.error("TLS Error for #{hostname}: #{inspect(error)}")
  end
end
