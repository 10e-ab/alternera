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
  require Ash.Query

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.Settings
  alias ReactiveProxy.SSL.{HostnameMatcher, UpstreamCaCertificate}
  alias UpstreamCaCertificate, as: CaCertificate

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
      # Use Settings facade for clean API
      case Settings.get_settings(tenant_id) do
        settings when is_map(settings) and map_size(settings) > 0 ->
          skip_hosts = Map.get(settings, :ssl_skip_verification_hostnames, [])

          # Convert cached settings to SSL settings format
          ssl_settings = %{
            verification_mode: Map.get(settings, :ssl_verification_mode, :verify_peer),
            trust_store_source:
              determine_trust_store_source(
                Map.get(settings, :ssl_verification_mode, :verify_peer)
              ),
            verification_skip_hosts: skip_hosts,
            verify_hostname: true,
            max_chain_depth: 4,
            fail_if_no_peer_cert: false
          }

          {:ok, ssl_settings}

        _ ->
          Logger.debug("[CertVerifier] ETS cache miss for tenant #{tenant_id}, fetching from DB")
          # Cache miss, fetch from database
          fetch_ssl_settings(tenant_id)
      end
    else
      fetch_ssl_settings(tenant_id)
    end
  end

  # Fetch SSL settings from database
  defp fetch_ssl_settings(tenant_id) do
    case Tenant.get_by_id(%{id: tenant_id}, actor: ReactiveProxy.SystemActor.new()) do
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

    Logger.debug(
      "Building SSL options for #{hostname}, tenant #{tenant_id}, mode: #{ssl_settings.verification_mode}, trust_store: #{ssl_settings.trust_store_source}, skip: #{skip_verification?}"
    )

    # Determine the actual SSL verify mode
    # :verify_peer_custom_ca is our internal mode, but SSL only understands :verify_peer or :verify_none
    verification_mode =
      cond do
        skip_verification? ->
          :verify_none

        ssl_settings.verification_mode in [:verify_peer, :verify_peer_custom_ca] ->
          :verify_peer

        true ->
          :verify_none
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

    Logger.debug(
      "Final SSL options for #{hostname}: verify=#{verification_mode}, has_cacerts=#{Keyword.has_key?(ssl_opts, :cacerts)}"
    )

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
    Logger.info("Loading custom CA trust store for tenant #{tenant_id}")

    case load_custom_ca_certs(tenant_id) do
      [] ->
        Logger.warning(
          "No custom CA certificates found for tenant #{tenant_id}, verification may fail"
        )

        []

      cacerts ->
        Logger.info("Using #{length(cacerts)} custom CA certificates for tenant #{tenant_id}")

        # Add both partial_chain and verify_fun to accept leaf certificates as trust anchors
        # This mimics Java truststore behavior where leaf certs can be trust anchors
        [
          cacerts: cacerts,
          partial_chain: &partial_chain_anchor(cacerts, &1),
          verify_fun: {&verify_peer_custom/3, %{trusted_certs: cacerts}}
        ]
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
    all_cacerts = system_cas ++ custom_cas

    # Add partial_chain and verify_fun callbacks for custom certificates in combined mode
    [
      cacerts: all_cacerts,
      partial_chain: &partial_chain_anchor(custom_cas, &1),
      verify_fun: {&verify_peer_custom/3, %{trusted_certs: custom_cas}}
    ]
  end

  # Load custom CA certificates from database
  defp load_custom_ca_certs(tenant_id) do
    # Load CA certificates using Ash query with proper domain
    Logger.debug("Querying CA certificates for tenant_id: #{tenant_id}")

    query =
      CaCertificate
      |> Ash.Query.filter(tenant_id == ^tenant_id)

    Logger.debug("Query filter: #{inspect(query.filter)}")

    result =
      Ash.read(query,
        domain: ReactiveProxy.SSL,
        tenant: tenant_id,
        actor: ReactiveProxy.SystemActor.new()
      )

    Logger.debug("Ash.read result: #{inspect(result)}")

    case result do
      {:ok, ca_certificates} ->
        Logger.info(
          "Loading #{length(ca_certificates)} custom CA certificates for tenant #{tenant_id}"
        )

        certs =
          Enum.flat_map(ca_certificates, fn ca_cert ->
            Logger.debug("Processing CA certificate: #{ca_cert.name}")
            # cert_pem is already a PEM-encoded string in the database
            pem_data = ca_cert.cert_pem

            # Decode PEM to DER format
            case :public_key.pem_decode(pem_data) do
              [] ->
                Logger.warning("Failed to decode CA certificate #{ca_cert.id}: empty PEM")
                []

              pem_entries ->
                Logger.debug(
                  "Decoded #{length(pem_entries)} PEM entries from certificate #{ca_cert.name}"
                )

                Enum.map(pem_entries, fn
                  {:Certificate, der_cert, :not_encrypted} -> der_cert
                  _ -> nil
                end)
                |> Enum.reject(&is_nil/1)
            end
          end)

        Logger.info("Loaded #{length(certs)} DER certificates for tenant #{tenant_id}")
        certs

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

  # Custom verify function
  # This allows us to accept self-signed certificates that are in our trust store
  defp verify_peer_custom(otp_cert, event, user_state) do
    Logger.debug("verify_peer_custom called with event: #{inspect(event)}")

    case event do
      {:bad_cert, :selfsigned_peer} ->
        # Extract DER-encoded certificate from OTP certificate
        der_cert = :public_key.pkix_encode(:OTPCertificate, otp_cert, :otp)
        trusted_certs = Map.get(user_state, :trusted_certs, [])

        Logger.info(
          "Checking if self-signed certificate matches one of #{length(trusted_certs)} trusted certificates"
        )

        # Check if this certificate is in our trusted list
        if Enum.member?(trusted_certs, der_cert) do
          Logger.info("Self-signed certificate matches a trusted certificate, accepting")
          {:valid, user_state}
        else
          Logger.warning(
            "Self-signed certificate does not match any trusted certificate, rejecting"
          )

          {:fail, :selfsigned_peer}
        end

      {:bad_cert, reason} ->
        # Other bad_cert reasons: use default behavior (fail)
        Logger.debug("Certificate error: #{reason}, using default behavior")
        {:fail, reason}

      :valid ->
        # Certificate is valid, continue
        {:valid, user_state}

      :valid_peer ->
        # Peer certificate is valid, continue
        {:valid, user_state}

      {:extension, _extension} ->
        # Unknown extension, let default handler decide
        {:unknown, user_state}

      _ ->
        # Unknown event, let default handler decide
        Logger.debug("Unknown verification event: #{inspect(event)}")
        {:unknown, user_state}
    end
  end

  # Partial chain anchor function
  # This allows leaf certificates to act as trust anchors, similar to Java truststores
  # If any certificate in the chain matches one of our trusted certificates, accept it
  defp partial_chain_anchor(trusted_certs, chain) do
    Logger.info(
      "partial_chain_anchor called with #{length(chain)} certificates in chain, #{length(trusted_certs)} trusted certificates"
    )

    # Log chain details
    Enum.each(Enum.with_index(chain), fn {cert, idx} ->
      Logger.debug("Chain cert #{idx}: #{byte_size(cert)} bytes")
    end)

    # Convert trusted_certs to MapSet for O(1) lookups instead of O(n) with Enum.member?
    trusted_set = MapSet.new(trusted_certs)

    # Check if any certificate in the chain matches our trusted certificates
    match_result =
      Enum.find_index(chain, fn cert ->
        MapSet.member?(trusted_set, cert)
      end)

    case match_result do
      nil ->
        # No match found, continue normal validation
        Logger.warning("No matching certificate found in chain")
        :unknown_ca

      idx ->
        # Found a matching certificate, use it as trust anchor
        Logger.info(
          "Found matching certificate at index #{idx} in chain, accepting as trust anchor"
        )

        {:trusted_ca, Enum.at(chain, idx)}
    end
  end
end
