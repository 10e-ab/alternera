defmodule ReactiveProxy.Proxy.TlsInfoExtractor do
  @moduledoc """
  Extracts TLS metadata and certificate information from SSL sockets.

  Used by ConnectionRecorder to capture TLS version, cipher suite, ALPN protocol,
  SNI hostname, and server/proxy certificate details for connection recording.
  """

  require Logger

  alias ReactiveProxy.SSL.CertificateExtractor

  @proxy_cert_cache :proxy_cert_info_cache

  @doc """
  Initialize the proxy cert info cache ETS table.
  Call once during application startup.
  """
  def init_cache do
    if :ets.info(@proxy_cert_cache, :size) == :undefined do
      :ets.new(@proxy_cert_cache, [:named_table, :public, :set, {:read_concurrency, true}])
    end

    :ok
  end

  @doc """
  Invalidate the proxy cert cache for a specific cert file path.
  Call when CertificateManager regenerates certificates.
  """
  def invalidate_proxy_cert_cache(cert_file) do
    if :ets.info(@proxy_cert_cache, :size) != :undefined do
      :ets.delete(@proxy_cert_cache, cert_file)
    end

    :ok
  end

  @doc """
  Extract TLS connection information from an SSL socket.

  Returns a map with `:tls_version`, `:cipher_suite`, `:sni_hostname`, and
  `:tls_session_resumed`. Returns an empty map if extraction fails.
  """
  @spec extract_tls_info(:ssl.sslsocket()) :: map()
  def extract_tls_info(ssl_socket) do
    case :ssl.connection_information(ssl_socket, [
           :protocol,
           :selected_cipher_suite,
           :sni_hostname,
           :session_resumption
         ]) do
      {:ok, info} ->
        %{
          tls_version: format_tls_version(info[:protocol]),
          cipher_suite: format_cipher_suite(info[:selected_cipher_suite]),
          sni_hostname: format_sni_hostname(info[:sni_hostname]),
          tls_session_resumed: normalize_session_resumption(info[:session_resumption])
        }

      {:error, reason} ->
        Logger.debug("[TlsInfoExtractor] Failed to get connection info: #{inspect(reason)}")
        %{}
    end
  end

  @doc """
  Normalize `:ssl.connection_information`'s `:session_resumption` value for
  recording: a boolean passes through (TLS 1.2 session-ID reuse or TLS 1.3
  PSK); anything else means the runtime couldn't say — nil (unknown), never
  a fabricated false. The nil-vs-false distinction is load-bearing: the
  Monitor renders the field only for booleans, so "unknown" must not read
  as "full handshake". Shared by the inbound MITM path and both outbound
  codecs (H1Connection, H2ConnectionHolder).
  """
  @spec normalize_session_resumption(term()) :: boolean() | nil
  def normalize_session_resumption(resumed) when is_boolean(resumed), do: resumed
  def normalize_session_resumption(_), do: nil

  @doc """
  Extract the ALPN negotiated protocol from an SSL socket.
  Returns nil if no protocol was negotiated.
  """
  @spec extract_alpn_protocol(:ssl.sslsocket()) :: String.t() | nil
  def extract_alpn_protocol(ssl_socket) do
    case :ssl.negotiated_protocol(ssl_socket) do
      {:ok, protocol} -> protocol
      {:error, _} -> nil
    end
  end

  @doc """
  Extract upstream server certificate information from an SSL socket.

  Returns a map with certificate details (subject, issuer, fingerprint, validity, key info)
  or an empty map if extraction fails.
  """
  @spec extract_server_cert_info(:ssl.sslsocket()) :: map()
  def extract_server_cert_info(ssl_socket) do
    case :ssl.peercert(ssl_socket) do
      {:ok, cert_der} ->
        case CertificateExtractor.parse_certificate(cert_der) do
          {:ok, info} ->
            %{
              server_cert_fingerprint: info.fingerprint_sha256,
              server_cert_subject: info.subject,
              server_cert_issuer: info.issuer,
              server_cert_valid_from: info.valid_from,
              server_cert_valid_until: info.valid_until,
              server_cert_key_type: to_string(info.key_type),
              server_cert_key_size: info.key_size,
              server_cert_san: info[:san]
            }

          {:error, reason} ->
            Logger.warning("[TlsInfoExtractor] Failed to parse server cert: #{inspect(reason)}")

            %{}
        end

      {:error, reason} ->
        Logger.debug("[TlsInfoExtractor] No peer cert available: #{inspect(reason)}")
        %{}
    end
  end

  @doc """
  Extract proxy certificate info from a cert file path.
  Uses ETS cache to avoid re-reading/parsing the same cert file.

  Returns a map with `:proxy_cert_fingerprint`, `:proxy_cert_subject`, `:proxy_cert_valid_until`
  or an empty map if extraction fails.
  """
  @spec extract_proxy_cert_info(String.t()) :: map()
  def extract_proxy_cert_info(cert_file) when is_binary(cert_file) do
    case lookup_proxy_cert_cache(cert_file) do
      {:ok, cached} ->
        cached

      :miss ->
        info = do_extract_proxy_cert_info(cert_file)
        cache_proxy_cert_info(cert_file, info)
        info
    end
  end

  def extract_proxy_cert_info(_), do: %{}

  # Private helpers

  defp do_extract_proxy_cert_info(cert_file) do
    case File.read(cert_file) do
      {:ok, pem} ->
        case CertificateExtractor.extract_from_pem(pem) do
          {:ok, info} ->
            %{
              proxy_cert_fingerprint: info.fingerprint_sha256,
              proxy_cert_subject: info.subject,
              proxy_cert_valid_until: info.valid_until
            }

          {:error, reason} ->
            Logger.warning(
              "[TlsInfoExtractor] Failed to parse proxy cert #{cert_file}: #{inspect(reason)}"
            )

            %{}
        end

      {:error, reason} ->
        Logger.warning(
          "[TlsInfoExtractor] Failed to read proxy cert #{cert_file}: #{inspect(reason)}"
        )

        %{}
    end
  end

  defp lookup_proxy_cert_cache(cert_file) do
    if :ets.info(@proxy_cert_cache, :size) != :undefined do
      case :ets.lookup(@proxy_cert_cache, cert_file) do
        [{^cert_file, info}] -> {:ok, info}
        [] -> :miss
      end
    else
      :miss
    end
  end

  defp cache_proxy_cert_info(cert_file, info) do
    if :ets.info(@proxy_cert_cache, :size) != :undefined do
      :ets.insert(@proxy_cert_cache, {cert_file, info})
    end
  end

  defp format_tls_version(nil), do: nil
  defp format_tls_version(:"tlsv1.3"), do: "TLS 1.3"
  defp format_tls_version(:"tlsv1.2"), do: "TLS 1.2"
  defp format_tls_version(:"tlsv1.1"), do: "TLS 1.1"
  defp format_tls_version(:tlsv1), do: "TLS 1.0"
  defp format_tls_version(other), do: inspect(other)

  defp format_cipher_suite(nil), do: nil

  defp format_cipher_suite(suite) when is_map(suite) do
    # OTP 23+ returns a map like %{cipher: :aes_256_gcm, key_exchange: :ecdhe_rsa, ...}
    parts =
      [
        suite[:key_exchange],
        suite[:cipher],
        suite[:mac],
        suite[:prf]
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&Atom.to_string/1)

    Enum.join(parts, "_")
  end

  defp format_cipher_suite(suite) when is_tuple(suite) do
    # Older OTP format
    inspect(suite)
  end

  defp format_cipher_suite(suite), do: inspect(suite)

  defp format_sni_hostname(nil), do: nil
  defp format_sni_hostname(hostname) when is_list(hostname), do: to_string(hostname)
  defp format_sni_hostname(hostname) when is_binary(hostname), do: hostname
  defp format_sni_hostname(:undefined), do: nil
  defp format_sni_hostname(_), do: nil
end
