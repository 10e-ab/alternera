defmodule AliveProxy.SSL.TLSConfig do
  @moduledoc """
  TLS configuration module inspired by mitmproxy's approach.
  Provides robust cipher suite and protocol configuration for compatibility.
  """

  require Logger

  # mitmproxy's default cipher list for maximum compatibility
  # Source: https://github.com/mitmproxy/mitmproxy/blob/main/mitmproxy/net/tls.py
  @default_ciphers [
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

  @doc """
  Get SSL options for server-side TLS (accepting client connections)
  """
  def get_server_ssl_options(cert_file, key_file, hostname \\ nil) do
    # Simplified, more compatible SSL options
    base_opts = [
      certfile: cert_file,
      keyfile: key_file,

      # Only specify TLS 1.2 for maximum compatibility
      versions: [:"tlsv1.2"],

      # Don't specify ciphers - let Erlang use defaults
      # ciphers: get_cipher_list(hostname),

      # Security options
      verify: :verify_none,
      fail_if_no_peer_cert: false,

      # Performance options
      reuse_sessions: true,
      secure_renegotiate: true,

      # Mode options
      mode: :binary,
      active: false,
      packet: :raw,

      # Debug options - comment out in production
      log_level: :debug,
      log_alert: true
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

      # Performance
      reuse_sessions: true,

      # Mode
      mode: :binary,
      active: false,

      # Debug options - comment out in production
      log_level: :debug,
      log_alert: true
    ]
  end

  # Get supported TLS versions based on hostname
  defp get_supported_versions(hostname) do
    cond do
      # Some old servers don't support TLS 1.3
      hostname && String.contains?(hostname, ".windows.net") ->
        [:"tlsv1.2", :"tlsv1.1"]

      # Modern servers should support everything
      true ->
        [:"tlsv1.3", :"tlsv1.2", :"tlsv1.1", :tlsv1]
    end
  end

  # Get cipher list based on hostname
  defp get_cipher_list(hostname) do
    cond do
      # Google domains seem to have issues - use their preferred ciphers
      hostname && String.contains?(hostname, "google") ->
        # Google's preferred cipher order
        [
          "ECDHE-ECDSA-AES128-GCM-SHA256",
          "ECDHE-RSA-AES128-GCM-SHA256",
          "ECDHE-ECDSA-AES256-GCM-SHA384",
          "ECDHE-RSA-AES256-GCM-SHA384",
          "ECDHE-ECDSA-CHACHA20-POLY1305",
          "ECDHE-RSA-CHACHA20-POLY1305"
        ] ++ @default_ciphers

      # Microsoft domains
      hostname &&
          (String.contains?(hostname, "microsoft") ||
             String.contains?(hostname, "msft")) ->
        # Microsoft's preferred ciphers
        [
          "ECDHE-RSA-AES256-GCM-SHA384",
          "ECDHE-RSA-AES128-GCM-SHA256",
          "ECDHE-RSA-AES256-SHA384",
          "ECDHE-RSA-AES128-SHA256"
        ] ++ @default_ciphers

      # Default comprehensive list
      true ->
        @default_ciphers
    end
    |> Enum.uniq()
    |> format_cipher_list()
  end

  # Format cipher list for Erlang SSL
  defp format_cipher_list(ciphers) do
    # For Erlang/OTP 23+, we can use string cipher names
    # For older versions, we'd need to convert to tuples
    ciphers
  end

  # Get SNI hosts configuration
  defp get_sni_hosts(_hostname) do
    # Return empty list - we handle SNI differently
    []
  end

  # Get DH parameters (for DHE cipher suites)
  defp get_dh_params do
    # Use 2048-bit DH params for security
    # In production, you'd load this from a file
    :undefined
  end

  # Add hostname-specific SSL options
  defp add_hostname_options(opts, nil), do: opts

  defp add_hostname_options(opts, hostname) do
    cond do
      # Special handling for problematic domains
      String.contains?(hostname, "googlesyndication.com") ||
        String.contains?(hostname, "doubleclick.net") ||
          String.contains?(hostname, "ampproject.org") ->
        # These domains seem to have issues with TLS 1.3
        opts
        |> Keyword.put(:versions, [:"tlsv1.2"])

      # CloudFlare domains
      String.contains?(hostname, "cloudflare") ->
        opts
        |> Keyword.put(:versions, [:"tlsv1.3", :"tlsv1.2"])

      true ->
        opts
    end
  end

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
