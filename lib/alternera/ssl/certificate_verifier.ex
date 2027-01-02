defmodule Alternera.SSL.CertificateVerifier do
  @moduledoc """
  Builds SSL/TLS options for HTTP clients based on tenant certificate verification settings.

  This module is the central integration point for certificate verification, combining:
  - TenantSslSettings configuration
  - Custom CA certificates
  - Hostname skip lists with wildcard matching
  - The installation's trusted roots (the host's store, less what an
    operator turned off) and blocklists
    (`Alternera.SSL.TrustStore`): the anchors of `:verify_peer`, and
    the certificates refused anywhere in a chain in every verifying mode

  ## Usage

      # Get SSL options for a tenant
      {:ok, ssl_opts} = CertificateVerifier.get_ssl_options(tenant_id, "api.example.com")

      # Use with Mint or Finch
      Mint.HTTP.connect(:https, "api.example.com", 443, transport_opts: [ssl_opts])
  """

  require Logger
  require Ash.Query
  require Alternera.SSL.X509

  alias Alternera.Accounts.Tenant
  alias Alternera.KeptReads
  alias Alternera.ReservedUpstreams
  alias Alternera.Settings

  alias Alternera.SSL.{
    ClientIdentityStore,
    HostnameMatcher,
    KeyExchangePolicy,
    TrustStore,
    UpstreamCaCertificate,
    X509
  }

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
  - `:cacerts` under `:verify_peer` - The installation's trusted roots (`TrustStore.anchors/1`)
  - `:verify_fun` - Custom verification function (for hostname skip list)
  - `:customize_hostname_check` - Hostname verification options
  - `:depth` - Maximum certificate chain depth
  - `:certs_keys` - Upstream client identity (feature 028), present only
    when an active client certificate's host patterns match `hostname`

  Returns `{:error, reason}` if SSL settings cannot be loaded, or
  `{:error, {:client_identity_unavailable, _}}` when a matching client
  identity exists but its stored key cannot be recovered (fail-closed).
  """
  @spec get_ssl_options(String.t(), String.t(), keyword()) :: {:ok, keyword()} | {:error, term()}
  def get_ssl_options(tenant_id, hostname, opts \\ [])
      when is_binary(tenant_id) and is_binary(hostname) do
    case get_ssl_options_with_identity(tenant_id, hostname, opts) do
      {:ok, ssl_opts, _fingerprint} -> {:ok, ssl_opts}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Like `get_ssl_options/3`, but also returns the SHA-256 fingerprint of
  the upstream client certificate attached to the options (or `nil` when
  no identity matched `hostname`).

  Pooled callers need the fingerprint for the connection-pool key
  (feature 028, FR-010): connections dialed under different client
  identities must never be interchanged, so the identity is part of the
  key. Non-pooled callers (WebSocket, replay) can keep using
  `get_ssl_options/3` — the emitted options are identical.

  Fail-closed (FR-011): a matching identity whose stored key cannot be
  recovered returns `{:error, {:client_identity_unavailable, ...}}` —
  never options without the identity, which would reproduce the
  upstream's mTLS rejection with a more confusing symptom.

  A name an installed plugin claims (`Alternera.ReservedUpstreams`)
  takes the plugin's options instead, with no identity: what it serves is
  the plugin's own, which no tenant setting describes. Only the plugin's own
  call gets that far; the SSRF guard refuses the name to everyone else.
  """
  @spec get_ssl_options_with_identity(String.t(), String.t(), keyword()) ::
          {:ok, keyword(), fingerprint :: String.t() | nil} | {:error, term()}
  def get_ssl_options_with_identity(tenant_id, hostname, opts \\ [])
      when is_binary(tenant_id) and is_binary(hostname) do
    case ReservedUpstreams.tls(hostname) do
      :not_reserved ->
        tenant_ssl_options(tenant_id, hostname, opts)

      {:ok, ssl_opts} ->
        {:ok, ssl_opts, nil}

      {:error, reason} = error ->
        Logger.warning("No TLS options for the plugin's name #{hostname}: #{inspect(reason)}")
        error
    end
  end

  defp tenant_ssl_options(tenant_id, hostname, opts) do
    cache_ssl_settings? = Keyword.get(opts, :cache_ssl_settings?, true)

    with {:ok, ssl_settings} <- load_ssl_settings(tenant_id, cache_ssl_settings?),
         {:ok, ssl_opts} <- build_ssl_options(ssl_settings, hostname, tenant_id),
         ssl_opts = ssl_opts ++ KeyExchangePolicy.upstream_options(tenant_id, hostname),
         {:ok, ssl_opts, fingerprint} <- attach_client_identity(ssl_opts, tenant_id, hostname) do
      {:ok, ssl_opts, fingerprint}
    else
      {:error, reason} = error ->
        Logger.warning(
          "Failed to get SSL options for tenant #{tenant_id}, host #{hostname}: #{inspect(reason)}"
        )

        error
    end
  end

  @doc """
  The options for a dial that has no tenant, and so no verification policy
  to read: the peer is verified against the installation's trusted roots
  (`TrustStore.anchors/1`), refusing its blocklist, and for
  `hostname`, which is what a tenant gets until it changes its settings.
  No client identity is attached, since an identity belongs to a tenant.
  """
  @spec default_ssl_options(String.t()) :: keyword()
  def default_ssl_options(hostname) when is_binary(hostname) do
    {:ok, ssl_opts} =
      build_ssl_options(
        %{
          verification_mode: :verify_peer,
          trust_store_source: :system,
          verification_skip_hosts: [],
          verify_hostname: true,
          max_chain_depth: 4
        },
        hostname,
        nil
      )

    ssl_opts
  end

  @doc """
  An `:ssl.connect` error reason with the value of a refused option taken
  out.

  `:ssl` answers an option it does not accept with the option's value
  (`{:options, {:key, value}}`), and the options of an upstream dial carry
  the tenant's decrypted client key (`certs_keys`). Every dial site passes
  its error through here before returning it, because the callers log the
  reason with `inspect/1`.
  """
  @spec scrub_connect_error(term()) :: term()
  def scrub_connect_error({:options, {option, _value}}), do: {:options, {option, :redacted}}
  def scrub_connect_error({:options, _value}), do: {:options, :redacted}
  def scrub_connect_error(reason), do: reason

  # Attach the tenant's upstream client identity (feature 028), if one is
  # scoped to this hostname. Deliberately OUTSIDE build_ssl_options/3's
  # verify-mode branching: presenting OUR identity is orthogonal to whether
  # we verify THEIRS, and the skip-list + client-cert combination is the
  # first thing users try when debugging a new mTLS endpoint.
  defp attach_client_identity(ssl_opts, tenant_id, hostname) do
    case ClientIdentityStore.select(tenant_id, hostname) do
      :none ->
        {:ok, ssl_opts, nil}

      {:ok, identity} ->
        Logger.debug(
          "Attaching client certificate #{identity.fingerprint_sha256} for #{hostname}"
        )

        # Leaf-first DER list — OTP signs CertificateVerify with the key
        # paired against element 0 (research R2, probed on OTP 29).
        certs_keys = [%{cert: identity.cert_ders, key: identity.key}]
        {:ok, ssl_opts ++ [certs_keys: certs_keys], identity.fingerprint_sha256}

      {:error, :poisoned} ->
        {:error, {:client_identity_unavailable, :poisoned}}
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
            max_chain_depth: 4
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
    case Tenant.get_by_id(%{id: tenant_id}, actor: Alternera.SystemActor.new()) do
      {:ok, tenant} ->
        # Convert tenant SSL attributes to settings format
        settings = %{
          verification_mode: tenant.ssl_verification_mode || :verify_peer,
          trust_store_source: determine_trust_store_source(tenant.ssl_verification_mode),
          verification_skip_hosts: tenant.ssl_skip_verification_hostnames || [],
          verify_hostname: true,
          max_chain_depth: 4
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

    # Build base SSL options. (`fail_if_no_peer_cert` is a SERVER-role
    # option and was emitted here for years by accident — removed in 028
    # so it can't masquerade as the client-identity hook.)
    ssl_opts = [
      verify: verification_mode,
      depth: ssl_settings.max_chain_depth
    ]

    # Add CA certificates based on trust store source
    ssl_opts =
      if verification_mode == :verify_peer do
        ssl_opts ++
          trust_store_options(ssl_settings.trust_store_source, tenant_id, %{
            hostname: hostname,
            verify_hostname?: ssl_settings.verify_hostname
          }) ++
          hostname_verification_options(ssl_settings.verify_hostname, hostname)
      else
        ssl_opts
      end

    ssl_opts =
      if verification_mode == :verify_peer,
        do: refuse_distrusted(ssl_opts, TrustStore.distrusted(tenant_id)),
        else: ssl_opts

    Logger.debug(
      "Final SSL options for #{hostname}: verify=#{verification_mode}, has_cacerts=#{Keyword.has_key?(ssl_opts, :cacerts)}"
    )

    {:ok, ssl_opts}
  end

  # Get trust store options (cacerts or cacertfile)
  # The installation's trusted roots, less what the tenant distrusts
  # (`TrustStore`). An empty list is passed as it is: a dial with no anchor
  # fails rather than fall back to roots the operator turned off.
  defp trust_store_options(:system, tenant_id, _peer) do
    case TrustStore.anchors(tenant_id) do
      [] ->
        Logger.warning(
          "No trusted root is enabled for tenant #{inspect(tenant_id)}; every verified dial fails"
        )

        [cacerts: []]

      cacerts ->
        [cacerts: cacerts]
    end
  end

  defp trust_store_options(:custom, tenant_id, peer) do
    # Use only custom CA certificates
    Logger.info("Loading custom CA trust store for tenant #{tenant_id}")

    case drop_distrusted(load_custom_ca_certs(tenant_id), tenant_id) do
      [] ->
        Logger.warning(
          "No custom CA certificate is trusted for tenant #{tenant_id}; every verified dial fails"
        )

        # Said outright: with no `cacerts` the HTTP client adds the operating
        # system's own roots.
        [cacerts: []]

      pinned ->
        trusted = Enum.map(pinned, fn {der, _pinned_host, _ca?} -> der end)
        Logger.info("Using #{length(trusted)} custom CA certificates for tenant #{tenant_id}")
        peer = Map.put(peer, :pinned_hosts, pinned_hosts(pinned))

        # Only the certificates that may sign for this host go to OTP as
        # anchors (`issuer_anchors/2`): OTP checks neither `basicConstraints`
        # nor a host on an anchor, so any certificate in `cacerts` signs for
        # every host.
        issuers = issuer_anchors(pinned, peer)

        # Add both partial_chain and verify_fun to accept leaf certificates as trust anchors
        # This mimics Java truststore behavior where leaf certs can be trust anchors
        [
          cacerts: issuers,
          partial_chain: &partial_chain_anchor(trusted, issuers, peer, &1),
          verify_fun: {&verify_peer_custom/3, %{trusted_certs: trusted, peer: peer}}
        ]
    end
  end

  defp trust_store_options(:combined, tenant_id, peer) do
    # Use both system and custom CA certificates
    system_cas = TrustStore.anchors(tenant_id)

    pinned = drop_distrusted(load_custom_ca_certs(tenant_id), tenant_id)
    custom_certs = Enum.map(pinned, fn {der, _pinned_host, _ca?} -> der end)
    peer = Map.put(peer, :pinned_hosts, pinned_hosts(pinned))
    issuers = issuer_anchors(pinned, peer)

    # Add partial_chain and verify_fun callbacks for custom certificates in combined mode
    [
      cacerts: system_cas ++ issuers,
      partial_chain: &partial_chain_anchor(custom_certs, issuers, peer, &1),
      verify_fun: {&verify_peer_custom/3, %{trusted_certs: custom_certs, peer: peer}}
    ]
  end

  # The tenant's own certificates that may sign the certificate of the host
  # being dialed: the CAs among them. One stored for a host (a self-signed
  # certificate extracted from it carries `CA:TRUE` more often than not)
  # signs for that host only, unless the tenant has hostname verification
  # off. Every other certificate of the list is trusted only as the peer's
  # own (`peer_anchor_allowed?/2`), so the key of one trusted server cannot
  # issue a certificate for another upstream.
  defp issuer_anchors(pinned, peer) do
    any_host? = Map.get(peer, :verify_hostname?) == false
    host = peer |> Map.get(:hostname) |> to_string() |> normalize_host()

    pinned
    |> Enum.filter(fn {_der, pinned_host, ca?} ->
      ca? and (any_host? or is_nil(pinned_host) or normalize_host(pinned_host) == host)
    end)
    |> Enum.map(fn {der, _pinned_host, _ca?} -> der end)
    |> Enum.uniq()
  end

  # Whether a certificate may sign others: `basicConstraints` says `CA:TRUE`
  # and `keyUsage`, where present, allows `keyCertSign` (RFC 5280 4.2.1.9,
  # 4.2.1.3). A certificate with no `basicConstraints` (version 1 included)
  # is not a CA.
  @basic_constraints_oid {2, 5, 29, 19}
  @key_usage_oid {2, 5, 29, 15}

  defp ca_certificate?(der) do
    case X509.decode_otp_certificate(der) do
      {:ok, otp_cert} ->
        extensions =
          otp_cert
          |> X509.otp_certificate(:tbsCertificate)
          |> X509.otp_tbs_certificate(:extensions)

        extensions = if is_list(extensions), do: extensions, else: []

        match?(
          {:BasicConstraints, true, _path_len},
          extension_value(extensions, @basic_constraints_oid)
        ) and
          key_usage_allows_signing?(extension_value(extensions, @key_usage_oid))

      :error ->
        Logger.warning("Could not decode a custom CA certificate; it is not taken as a CA")
        false
    end
  end

  defp extension_value(extensions, oid) do
    Enum.find_value(extensions, fn ext ->
      if X509.extension(ext, :extnID) == oid, do: X509.extension(ext, :extnValue)
    end)
  end

  defp key_usage_allows_signing?(nil), do: true
  defp key_usage_allows_signing?(usages) when is_list(usages), do: :keyCertSign in usages
  defp key_usage_allows_signing?(_other), do: false

  # A tenant's custom CAs without the ones the installation or the tenant
  # distrusts: a blocked certificate is never an anchor.
  defp drop_distrusted(pinned, tenant_id) do
    distrusted = TrustStore.distrusted(tenant_id)

    if MapSet.size(distrusted) == 0 do
      pinned
    else
      Enum.reject(pinned, fn {der, _host, _ca?} ->
        MapSet.member?(distrusted, X509.fingerprint(der))
      end)
    end
  end

  # Refuses a chain that carries a distrusted certificate (the installation's
  # blocklist and the tenant's own, `TrustStore.distrusted/1`). The anchor
  # is kept out of `cacerts` above; every other certificate of the path
  # passes through `verify_fun`, so the check wraps the one the options
  # already carry, or OTP's default behaviour when there is none.
  defp refuse_distrusted(ssl_opts, distrusted) do
    if MapSet.size(distrusted) == 0 do
      ssl_opts
    else
      inner =
        case Keyword.fetch(ssl_opts, :verify_fun) do
          {:ok, {fun, state}} -> {fun, state}
          :error -> nil
        end

      Keyword.put(
        ssl_opts,
        :verify_fun,
        {&verify_not_distrusted/3, %{distrusted: distrusted, inner: inner}}
      )
    end
  end

  @doc false
  # Public only so the test can drive it with OTP certificates.
  def verify_not_distrusted(otp_cert, event, %{distrusted: distrusted, inner: inner} = state) do
    case otp_fingerprint(otp_cert) do
      # Fails closed: a certificate the blocklist cannot be checked against
      # is refused, never let through to the inner verification.
      nil ->
        {:fail, {:bad_cert, :unfingerprintable}}

      fingerprint ->
        if MapSet.member?(distrusted, fingerprint) do
          Logger.warning(
            "Refused an upstream certificate on the trust blocklist: #{fingerprint} " <>
              "(#{X509.subject_string(otp_cert)})"
          )

          {:fail, :distrusted_certificate}
        else
          delegate_verify(otp_cert, event, state, inner)
        end
    end
  end

  defp delegate_verify(_otp_cert, event, state, nil) do
    case event do
      {:bad_cert, _} = reason -> {:fail, reason}
      {:extension, _} -> {:unknown, state}
      :valid -> {:valid, state}
      :valid_peer -> {:valid, state}
      _other -> {:unknown, state}
    end
  end

  defp delegate_verify(otp_cert, event, state, {fun, inner_state}) do
    case fun.(otp_cert, event, inner_state) do
      {:valid, next} -> {:valid, %{state | inner: {fun, next}}}
      {:unknown, next} -> {:unknown, %{state | inner: {fun, next}}}
      {:fail, _reason} = fail -> fail
    end
  end

  defp otp_fingerprint(otp_cert) do
    otp_cert |> then(&:public_key.pkix_encode(:OTPCertificate, &1, :otp)) |> X509.fingerprint()
  rescue
    error ->
      Logger.warning("Could not fingerprint an upstream certificate: #{inspect(error)}")
      nil
  end

  # The hosts each trusted certificate is pinned to, by certificate.
  defp pinned_hosts(pinned) do
    Enum.reduce(pinned, %{}, fn
      {_der, nil, _ca?}, acc ->
        acc

      {der, host, _ca?}, acc ->
        host = normalize_host(host)
        Map.update(acc, der, [host], &[host | &1])
    end)
  end

  # Load custom CA certificates from database
  # The tenant's custom CA certificates, decoded, from a cache that every
  # upstream TLS dial read the database for before 2026-11-02 (one read per
  # dial, none during an outage). A row is `{tenant_id, certs, expiry}`,
  # each certificate `{der, pinned_host, ca?}` (`ca_certificate?/1`, decided
  # once here rather than per dial):
  # fresh for `@ca_cache_ttl_ms`, then read again; a read that fails
  # answers with the stale row, re-armed for `@ca_failed_read_ttl_ms`, or
  # with no certificates when there is none. A write to the tenant's
  # certificates drops the row (`invalidate_ca_cache/1`).
  @ca_cache_table :upstream_ca_certificate_cache
  @ca_cache_ttl_ms 60_000
  @ca_failed_read_ttl_ms 5_000

  @doc "Creates the custom CA cache table. Called from `Application.start/2`."
  @spec init_cache() :: :ok
  def init_cache do
    if :ets.whereis(@ca_cache_table) == :undefined do
      :ets.new(@ca_cache_table, [:set, :public, :named_table, read_concurrency: true])
    end

    :ok
  end

  @doc "Drops a tenant's cached custom CA certificates: the next dial reads them again."
  @spec invalidate_ca_cache(String.t()) :: :ok
  def invalidate_ca_cache(tenant_id) do
    if :ets.whereis(@ca_cache_table) != :undefined, do: :ets.delete(@ca_cache_table, tenant_id)
    :ok
  end

  @doc "Reads the tenant's certificates ahead of its first dial."
  @spec warm(String.t()) :: :ok
  def warm(tenant_id) do
    load_custom_ca_certs(tenant_id)
    :ok
  end

  defp load_custom_ca_certs(tenant_id) do
    now = System.monotonic_time(:millisecond)

    case cached_ca_certs(tenant_id, now) do
      {:fresh, certs} ->
        certs

      {stale_or_miss, stale} ->
        case read_custom_ca_certs(tenant_id) do
          {:ok, certs} ->
            cache_ca_certs(tenant_id, certs, now + @ca_cache_ttl_ms)
            certs

          :error when stale_or_miss == :stale ->
            Logger.warning(
              "Answering with the #{length(stale)} custom CA certificates cached before " <>
                "for tenant #{tenant_id}"
            )

            cache_ca_certs(tenant_id, stale, now + @ca_failed_read_ttl_ms)
            stale

          :error ->
            []
        end
    end
  end

  defp cached_ca_certs(tenant_id, now) do
    case :ets.lookup(@ca_cache_table, tenant_id) do
      [{^tenant_id, certs, expiry}] when now < expiry -> {:fresh, certs}
      [{^tenant_id, certs, _expired}] -> {:stale, certs}
      [] -> {:miss, nil}
    end
  rescue
    # No table (a standalone start without `init_cache/0`): every dial reads.
    ArgumentError -> {:miss, nil}
  end

  defp cache_ca_certs(tenant_id, certs, expiry) do
    :ets.insert(@ca_cache_table, {tenant_id, certs, expiry})
  rescue
    ArgumentError -> false
  end

  defp read_custom_ca_certs(tenant_id) do
    # Load CA certificates using Ash query (the resource names its domain)
    Logger.debug("Querying CA certificates for tenant_id: #{tenant_id}")

    query =
      CaCertificate
      |> Ash.Query.filter(tenant_id == ^tenant_id)

    Logger.debug("Query filter: #{inspect(query.filter)}")

    result =
      KeptReads.read({:upstream_cas, tenant_id}, fn ->
        Ash.read(query,
          tenant: tenant_id,
          actor: Alternera.SystemActor.new()
        )
      end)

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

                # Every certificate of the row carries the row's pinned host
                # (see `peer_anchor_allowed?/2`), and whether it is a CA
                # (see `issuer_anchors/2`).
                pinned_host = Map.get(ca_cert, :pinned_host)

                Enum.map(pem_entries, fn
                  {:Certificate, der_cert, :not_encrypted} ->
                    {der_cert, pinned_host, ca_certificate?(der_cert)}

                  _ ->
                    nil
                end)
                |> Enum.reject(&is_nil/1)
            end
          end)

        Logger.info("Loaded #{length(certs)} DER certificates for tenant #{tenant_id}")
        {:ok, certs}

      {:error, reason} ->
        Logger.error("Failed to load CA certificates for tenant #{tenant_id}: #{inspect(reason)}")
        :error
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

        # Check if this certificate is in our trusted list, and trusted for
        # this host: accepting it here ends the validation, so the hostname
        # check that follows a validated path never runs for it.
        cond do
          not Enum.member?(trusted_certs, der_cert) ->
            Logger.warning(
              "Self-signed certificate does not match any trusted certificate, rejecting"
            )

            {:fail, :selfsigned_peer}

          peer_anchor_allowed?(der_cert, Map.get(user_state, :peer)) ->
            Logger.info("Self-signed certificate matches a trusted certificate, accepting")
            {:valid, user_state}

          true ->
            {:fail, :hostname_check_failed}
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
  #
  # The chain arrives as OTP's path: the peer's own certificate is last. When
  # the match is that certificate, OTP validates an empty path under it and
  # the hostname check, which runs for a validated peer, never does. So the
  # peer's own certificate is taken as an anchor only for a host it is
  # trusted for (`peer_anchor_allowed?/2`). A certificate above it is taken
  # only when it may sign for this host (`issuers`, see `issuer_anchors/2`),
  # and the path below it is validated, hostname included: a trusted
  # certificate that is not a CA, or a CA stored for another host, anchors
  # nothing it signed.
  defp partial_chain_anchor(trusted_certs, issuers, peer, chain) do
    Logger.info(
      "partial_chain_anchor called with #{length(chain)} certificates in chain, #{length(trusted_certs)} trusted certificates"
    )

    # Log chain details
    Enum.each(Enum.with_index(chain), fn {cert, idx} ->
      Logger.debug("Chain cert #{idx}: #{byte_size(cert)} bytes")
    end)

    # Convert to MapSets for O(1) lookups instead of O(n) with Enum.member?
    trusted_set = MapSet.new(trusted_certs)
    issuer_set = MapSet.new(issuers)
    peer_idx = length(chain) - 1

    # The first certificate of the chain that may anchor it: one that may
    # sign for this host, at any place, or a trusted one that is the peer's
    # own and stands for this host.
    match_result =
      chain
      |> Enum.with_index()
      |> Enum.find(fn {cert, idx} ->
        MapSet.member?(issuer_set, cert) or
          (idx == peer_idx and MapSet.member?(trusted_set, cert) and
             peer_anchor_allowed?(cert, peer))
      end)

    case match_result do
      nil ->
        # No match found, continue normal validation
        if Enum.any?(chain, &MapSet.member?(trusted_set, &1)) do
          Logger.warning(
            "A trusted certificate in the chain is not a CA trusted to sign for this host, " <>
              "or not the peer's own for it; not taken as the trust anchor"
          )
        else
          Logger.warning("No matching certificate found in chain")
        end

        :unknown_ca

      {anchor, idx} ->
        # Found a matching certificate, use it as trust anchor
        Logger.info(
          "Found matching certificate at index #{idx} in chain, accepting as trust anchor"
        )

        {:trusted_ca, anchor}
    end
  end

  # Whether a trusted certificate may stand as the peer's own certificate for
  # the host being dialed. It may when the tenant has hostname verification
  # off, when the certificate is pinned to this host (`pinned_host` of its
  # `UpstreamCaCertificate`, set when it was extracted from or imported for
  # the host), or when its own names cover the host. A pin is what makes a
  # self-signed certificate with other names usable for one host without
  # making it a credential for every host.
  defp peer_anchor_allowed?(_der, nil), do: true
  defp peer_anchor_allowed?(_der, %{verify_hostname?: false}), do: true

  defp peer_anchor_allowed?(der, %{hostname: hostname} = peer) do
    host = normalize_host(hostname)
    pinned = peer |> Map.get(:pinned_hosts, %{}) |> Map.get(der, [])

    allowed? = host in pinned or certificate_names_cover?(der, host)

    if not allowed? do
      Logger.warning(
        "Trusted certificate presented by #{hostname} is not pinned to that host and its " <>
          "names do not cover it, rejecting"
      )
    end

    allowed?
  end

  defp normalize_host(host) do
    host |> String.trim() |> String.downcase() |> String.trim_trailing(".")
  end

  defp certificate_names_cover?(der, host) do
    reference =
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, ip} -> {:ip, ip}
        {:error, _} -> {:dns_id, String.to_charlist(host)}
      end

    :public_key.pkix_verify_hostname(der, [reference],
      match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
    )
  rescue
    error ->
      Logger.warning(
        "Could not check the names of a trusted certificate against #{host}: " <>
          Exception.message(error)
      )

      false
  end
end
