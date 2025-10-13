defmodule ReactiveProxy.SSL.CertificateVerifier do
  @moduledoc """
  Builds SSL/TLS options for HTTP clients based on tenant certificate verification settings.

  This module is the central integration point for certificate verification, combining:
  - TenantSslSettings configuration
  - Custom CA certificates
  - Hostname skip lists with wildcard matching
  - System CA trust store

  ## Usage

      # Get SSL options for a tenant
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant_id, "api.example.com")

      # Use with Mint or Finch
      Mint.HTTP.connect(:https, "api.example.com", 443, transport_opts: [ssl_opts])
  """

  require Logger

  alias ReactiveProxy.Accounts.{Tenant, CaCertificate}
  alias ReactiveProxy.SSL.HostnameMatcher

  @doc """
  Get SSL options for making an HTTPS connection to the given hostname.

  Returns a keyword list of SSL options suitable for use with :ssl.connect/4,
  Mint.HTTP.connect/4, or Finch.build/4.

  ## Options

    * `:tenant_id` - (required) UUID of the tenant
    * `:hostname` - (required) Hostname being connected to
    * `:cache_ssl_settings?` - (optional, default: true) Cache SSL settings in process memory

  ## Examples

      iex> CertificateVerifier.get_ssl_options("tenant-uuid", "api.example.com")
      {:ok, [
        verify: :verify_peer,
        cacerts: [...],
        verify_fun: {&verify_fun/3, []},
        customize_hostname_check: [...]
      ]}

  ## Return value

  Returns `{:ok, ssl_opts}` where ssl_opts is a keyword list containing:

  - `:verify` - `:verify_peer` or `:verify_none`
  - `:cacerts` - List of DER-encoded CA certificates (when using custom or combined trust store)
  - `:cacertfile` - Path to system CA bundle (when using system trust store)
  - `:verify_fun` - Custom verification function (for hostname skip list)
  - `:customize_hostname_check` - Hostname verification options
  - `:depth` - Maximum certificate chain depth
  - `:fail_if_no_peer_cert` - Whether to fail if server doesn't provide cert

  Returns `{:error, reason}` if SSL settings cannot be loaded.
  """
  @spec get_ssl_options(String.t(), String.t(), keyword()) :: {:ok, keyword()} | {:error, term()}
  def get_ssl_options(tenant_id, hostname, opts \\ [])
      when is_binary(tenant_id) and is_binary(hostname) do
    cache_ssl_settings? = Keyword.get(opts, :cache_ssl_settings?, true)

    # Load SSL settings for tenant
    with {:ok, ssl_settings} <- load_ssl_settings(tenant_id, cache_ssl_settings?),
         {:ok, ssl_opts} <- build_ssl_options(ssl_settings, hostname, tenant_id) do
      {:ok, ssl_opts}
    else
      {:error, reason} = error ->
        Logger.warning(
          "Failed to get SSL options for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}"
        )

        error
    end
  end

  # Load SSL settings from cache or database
  defp load_ssl_settings(tenant_id, use_cache?) do
    if use_cache? do
      # Use SettingsCache GenServer for shared cache across all processes
      case ReactiveProxy.SettingsCache.get_settings(tenant_id) do
        settings when is_map(settings) and map_size(settings) > 0 ->
          # Convert cached settings to SSL settings format
          ssl_settings = %{
            verification_mode: Map.get(settings, :ssl_verification_mode, :verify_peer),
            trust_store_source:
              determine_trust_store_source(
                Map.get(settings, :ssl_verification_mode, :verify_peer)
              ),
            verification_skip_hosts: Map.get(settings, :ssl_skip_verification_hostnames, []),
            verify_hostname: true,
            max_chain_depth: 4,
            fail_if_no_peer_cert: false
          }

          {:ok, ssl_settings}

        _ ->
          # Cache miss, fetch from database
          fetch_ssl_settings(tenant_id)
      end
    else
      fetch_ssl_settings(tenant_id)
    end
  end

  # Fetch SSL settings from database
  defp fetch_ssl_settings(tenant_id) do
    case Tenant.get_by_id(%{id: tenant_id}, authorize?: false) do
      {:ok, tenant} ->
        # Convert tenant SSL attributes to settings format
        settings = %{
          verification_mode: tenant.ssl_verification_mode || :verify_peer,
          trust_store_source: determine_trust_store_source(tenant.ssl_verification_mode),
          verification_skip_hosts: tenant.ssl_skip_verification_hostnames || [],
          verify_hostname: true,
          max_chain_depth: 4,
          fail_if_no_peer_cert: false
        }

        {:ok, settings}

      {:error, reason} ->
        Logger.error("Failed to load tenant #{tenant_id}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Determine trust store source from verification mode
  defp determine_trust_store_source(:verify_peer), do: :system
  defp determine_trust_store_source(:verify_peer_custom_ca), do: :custom
  defp determine_trust_store_source(:verify_none), do: :system
  defp determine_trust_store_source(_), do: :system

  # Build SSL options from settings
  defp build_ssl_options(ssl_settings, hostname, tenant_id) do
    # Check if hostname should skip verification
    skip_verification? = HostnameMatcher.matches?(hostname, ssl_settings.verification_skip_hosts)

    verification_mode =
      if skip_verification? do
        :verify_none
      else
        ssl_settings.verification_mode
      end

    # Build base SSL options
    ssl_opts = [
      verify: verification_mode,
      depth: ssl_settings.max_chain_depth,
      fail_if_no_peer_cert: ssl_settings.fail_if_no_peer_cert
    ]

    # Add CA certificates based on trust store source
    ssl_opts =
      if verification_mode == :verify_peer do
        ssl_opts ++
          trust_store_options(ssl_settings.trust_store_source, tenant_id) ++
          hostname_verification_options(ssl_settings.verify_hostname, hostname)
      else
        ssl_opts
      end

    {:ok, ssl_opts}
  end

  # Get trust store options (cacerts or cacertfile)
  defp trust_store_options(:system, _tenant_id) do
    # Use system CA bundle
    case :public_key.cacerts_get() do
      [] ->
        Logger.warning("System CA bundle is empty, falling back to OTP default")
        []

      cacerts ->
        [cacerts: cacerts]
    end
  end

  defp trust_store_options(:custom, tenant_id) do
    # Use only custom CA certificates
    case load_custom_ca_certs(tenant_id) do
      [] ->
        Logger.warning(
          "No custom CA certificates found for tenant #{tenant_id}, verification may fail"
        )

        []

      cacerts ->
        [cacerts: cacerts]
    end
  end

  defp trust_store_options(:combined, tenant_id) do
    # Use both system and custom CA certificates
    system_cas =
      case :public_key.cacerts_get() do
        [] -> []
        cacerts -> cacerts
      end

    custom_cas = load_custom_ca_certs(tenant_id)

    [cacerts: system_cas ++ custom_cas]
  end

  # Load custom CA certificates from database
  defp load_custom_ca_certs(tenant_id) do
    case CaCertificate.for_tenant(tenant_id) do
      {:ok, ca_certificates} ->
        Enum.flat_map(ca_certificates, fn ca_cert ->
          case File.read(ca_cert.certificate_file_path) do
            {:ok, pem_data} ->
              # Decode PEM to DER format
              case :public_key.pem_decode(pem_data) do
                [] ->
                  Logger.warning("Failed to decode CA certificate #{ca_cert.id}: empty PEM")
                  []

                pem_entries ->
                  Enum.map(pem_entries, fn
                    {:Certificate, der_cert, :not_encrypted} -> der_cert
                    _ -> nil
                  end)
                  |> Enum.reject(&is_nil/1)
              end

            {:error, reason} ->
              Logger.error(
                "Failed to read CA certificate file #{ca_cert.certificate_file_path}: #{inspect(reason)}"
              )

              []
          end
        end)

      {:error, reason} ->
        Logger.error("Failed to load CA certificates for tenant #{tenant_id}: #{inspect(reason)}")
        []
    end
  end

  # Hostname verification options
  defp hostname_verification_options(true, hostname) do
    # Enable hostname verification with the target hostname
    [
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ],
      server_name_indication: to_charlist(hostname)
    ]
  end

  defp hostname_verification_options(false, _hostname) do
    # Disable hostname verification
    []
  end
end
