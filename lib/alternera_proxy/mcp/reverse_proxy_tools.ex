defmodule AlterneraProxy.Mcp.ReverseProxyTools do
  @moduledoc """
  MCP tools for managing reverse-proxy sites and server certificates
  (feature 026-reverse-proxy-support).

  Server certificate reads return metadata only — private key material
  (`key_pem` / `key_pem_encrypted`) is NEVER returned by any tool
  (contracts/server_certificates_api.md).
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxy.SSL.ServerCertificate
  require Logger

  actions do
    # --- Reverse Sites ---

    action :list_reverse_sites, :map do
      description """
      List reverse-proxy sites for the current tenant. `reverse_proxy_enabled`
      is the tenant's own switch: while it is off no site is served, whatever
      its `enabled`, and a `note` says so.
      """

      run fn _input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            ReverseSite
            |> load(:hostnames)
            |> sort(inserted_at: :desc)

          case Ash.read(query, opts) do
            {:ok, sites} ->
              answer = %{reverse_sites: Enum.map(sites, &format_site/1), count: length(sites)}
              {:ok, with_tenant_switch(answer, context.tenant)}

            {:error, error} ->
              Logger.error("Failed to list reverse sites: #{inspect(error)}")
              {:error, "Failed to list reverse sites: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_reverse_sites: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_reverse_site, :map do
      description "Get a specific reverse-proxy site by ID."

      argument :reverse_site_id, :string do
        description "UUID of the reverse site"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          get_opts = opts |> get_opts() |> Keyword.put(:load, [:hostnames])

          case Ash.get(ReverseSite, input.arguments[:reverse_site_id], get_opts) do
            {:ok, nil} ->
              {:error, "Reverse site not found"}

            {:ok, site} ->
              {:ok, format_site(site)}

            {:error, error} ->
              Logger.error("Failed to get reverse site: #{inspect(error)}")
              {:error, "Failed to get reverse site: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_reverse_site: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_reverse_site, :map do
      description """
      Create a reverse-proxy site mapping public hostnames to one upstream.

      Leave upstream_scheme, upstream_host and upstream_port all out to create
      an answer-only site: its pipelines answer every request, and a request
      no pipeline answered (or moved elsewhere with a rewrite) gets the
      proxy's own 404 Not Found. Give all three or none; a partial upstream is
      refused.

      Hostnames are claimed globally (across all tenants); wildcards like
      *.example.com are supported. Requires the reverse_proxy licensed feature.
      """

      argument :name, :string do
        description "Display name for the site"
        allow_nil? false
      end

      argument :hostnames, {:array, :string} do
        description "Public hostnames to claim (exact or wildcard like *.example.com)"
        allow_nil? false
        constraints min_length: 1
      end

      argument :upstream_scheme, :atom do
        description "Upstream scheme: http or https. Omit, with host and port, for an answer-only site"
        constraints one_of: [:http, :https]
      end

      argument :upstream_host, :string do
        description "Upstream host (IP or hostname). Omit, with scheme and port, for an answer-only site"
      end

      argument :upstream_port, :integer do
        description "Upstream port (1-65535). Omit, with scheme and host, for an answer-only site"
        constraints min: 1, max: 65_535
      end

      argument :enabled, :boolean do
        description "Per-site serving switch (default true)"
      end

      argument :host_header_policy, :atom do
        description "Host header handling: preserve (default) or rewrite"
        constraints one_of: [:preserve, :rewrite]
      end

      argument :forward_headers, :boolean do
        description "Inject X-Forwarded-For/Proto/Host headers (default true)"
      end

      argument :send_traceparent, :boolean do
        description "Write a W3C traceparent naming the exchange on a request that reaches the upstream without one (default false)"
      end

      argument :send_request_start, :boolean do
        description "Send X-Request-Start: t=<microseconds since the epoch> with the request's arrival at the proxy, replacing any client copy (default false)"
      end

      argument :send_server_timing, :boolean do
        description "Add the proxy's Server-Timing (alternera-total, alternera-pipeline, alternera-upstream) to the upstream's responses (default false)"
      end

      argument :server_certificate_id, :string do
        description "UUID of a server certificate for TLS serving (null = plain HTTP only)"
      end

      argument :client_certificate, :atom do
        description "Ask clients for a TLS certificate: off (default), optional (verify one if sent) or required (refuse a client without one). Needs a server certificate and client_ca_pem. The verified identity reaches the site's pipelines as ${client_cert.subject}, .common_name, .sans, .issuer, .serial, .fingerprint and .not_after"
        constraints one_of: [:off, :optional, :required]
      end

      argument :client_ca_pem, :string do
        description "PEM bundle of the CA certificates a client certificate must chain to"
      end

      argument :max_concurrent_connections, :integer do
        description "Most client connections this site holds open at once, per node (min 1). Null or omitted: no cap of its own; the tenant's quota still applies. Over it: 503, or GOAWAY on HTTP/2."
        constraints min: 1
      end

      argument :upstream_pool_size, :integer do
        description "Upstream HTTP/1.1 connections (1-#{Defaults.reverse_site_upstream_pool_size_max()}); null: #{Defaults.reverse_site_upstream_pool_size()}"
        constraints min: 1, max: Defaults.reverse_site_upstream_pool_size_max()
      end

      argument :upstream_http2_connections, :integer do
        description "Upstream HTTP/2 connections (1-#{Defaults.reverse_site_upstream_http2_connections_max()}); null: tenant's"
        constraints min: 1, max: Defaults.reverse_site_upstream_http2_connections_max()
      end

      argument :sign_in, :atom do
        description "Whether callers sign in: open (default; no one does), optional (a caller may; a request without a credential goes on anonymous) or required (a request without one that signs in is answered 401). Under both, a credential that does not sign in is answered 401. How: sign_in_methods. Changing it needs the client_auth licensed feature"
        constraints one_of: [:open, :optional, :required]
      end

      argument :api_key_header, :string do
        description "The request header the API key is read from, lower case (max 100 characters). Omit or null to read Authorization: Bearer <key>. Changing it needs the client_auth licensed feature"
      end

      argument :sign_in_methods, {:array, :atom} do
        description "How callers sign in under optional and required: any of api_key (a proxy user's API key), jwt (a token from one of trusted_issuer_ids), tenant_token (an access token from the tenant's own token endpoint, minted for this site), client_certificate (a proxy user's registered client certificate, asked for in the TLS handshake) and client_address (an IP address reserved to a proxy user that signs in by address; only when the request presents no other credential, and only the connection's own address: behind a load balancer it is the balancer's). Default [api_key]. Changing it needs the client_auth licensed feature"

        constraints items: [
                      one_of: [
                        :api_key,
                        :jwt,
                        :tenant_token,
                        :client_certificate,
                        :client_address
                      ]
                    ]
      end

      argument :trusted_issuer_ids, {:array, :uuid} do
        description "The trusted issuers (list_trusted_issuers) whose tokens sign callers in, for the jwt method; the whole list. Changing it needs the client_auth licensed feature"
      end

      argument :pass_token_upstream, :boolean do
        description "Whether a jwt that signed a caller in goes on upstream in Authorization, for one that checks it (default false: removed). Changing it needs the client_auth licensed feature"
      end

      argument :default_usage_plan_id, :uuid do
        description "The usage plan (list_usage_plans) of a caller that signs in with no plan of its own; null for none. Setting one needs the client_auth licensed feature"
      end

      argument :anonymous_usage_plan_id, :uuid do
        description "The usage plan of a caller that does not sign in, counted by its address; only where sign_in is optional; null for none. Setting one needs the client_auth licensed feature"
      end

      argument :rate_limit_fields, :boolean do
        description "Whether responses carry RateLimit-Policy and RateLimit fields for callers with a usage plan. Default false. Turning it on needs the client_auth licensed feature"
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          attrs =
            input.arguments
            |> Map.take([
              :name,
              :hostnames,
              :upstream_scheme,
              :upstream_host,
              :upstream_port,
              :enabled,
              :host_header_policy,
              :forward_headers,
              :send_traceparent,
              :send_request_start,
              :send_server_timing,
              :server_certificate_id,
              :max_concurrent_connections,
              :upstream_pool_size,
              :upstream_http2_connections,
              :client_certificate,
              :client_ca_pem,
              :sign_in,
              :sign_in_methods,
              :api_key_header,
              :trusted_issuer_ids,
              :pass_token_upstream,
              :default_usage_plan_id,
              :anonymous_usage_plan_id,
              :rate_limit_fields
            ])
            |> Map.reject(fn {_k, v} -> is_nil(v) end)
            |> Map.reject(fn {k, v} -> k == :api_key_header and v == "" end)

          with :ok <- require_client_auth_license(attrs, nil) do
            case Ash.create(ReverseSite, attrs, opts) do
              {:ok, site} ->
                {:ok, site |> load_hostnames(opts) |> format_site() |> with_off_note(tenant_id)}

              {:error, error} ->
                Logger.error("Failed to create reverse site: #{inspect(error)}")
                {:error, "Failed to create reverse site: #{ErrorMessage.detailed(error)}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in create_reverse_site: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :update_reverse_site, :map do
      description """
      Update a reverse-proxy site. Only provided fields are changed.
      Providing hostnames replaces the full hostname set.

      Send upstream_host: null to remove the upstream (scheme and port are
      cleared with it), making the site answer-only: its pipelines answer
      every request, and a request no pipeline answered gets the proxy's own
      404 Not Found. To give an answer-only site an upstream, send scheme,
      host and port together.
      """

      argument :reverse_site_id, :string do
        description "UUID of the reverse site to update"
        allow_nil? false
      end

      argument :name, :string, description: "Display name"

      argument :hostnames, {:array, :string} do
        description "Replacement hostname set (exact or wildcard)"
        constraints min_length: 1
      end

      argument :upstream_scheme, :atom do
        description "Upstream scheme: http or https"
        constraints one_of: [:http, :https]
      end

      argument :upstream_host, :string,
        description:
          "Upstream host (IP or hostname). Send null to remove the upstream (answer-only site)"

      argument :upstream_port, :integer do
        description "Upstream port (1-65535)"
        constraints min: 1, max: 65_535
      end

      argument :enabled, :boolean, description: "Per-site serving switch"

      argument :host_header_policy, :atom do
        description "Host header handling: preserve or rewrite"
        constraints one_of: [:preserve, :rewrite]
      end

      argument :forward_headers, :boolean,
        description: "Inject X-Forwarded-For/Proto/Host headers"

      argument :send_traceparent, :boolean do
        description "Write a W3C traceparent naming the exchange on a request that reaches the upstream without one"
      end

      argument :send_request_start, :boolean do
        description "Send X-Request-Start: t=<microseconds since the epoch> with the request's arrival at the proxy, replacing any client copy"
      end

      argument :send_server_timing, :boolean do
        description "Add the proxy's Server-Timing (alternera-total, alternera-pipeline, alternera-upstream) to the upstream's responses"
      end

      argument :server_certificate_id, :string do
        description "UUID of a server certificate for TLS serving"
      end

      argument :client_certificate, :atom do
        description "Ask clients for a TLS certificate: off (default), optional (verify one if sent) or required (refuse a client without one). Needs a server certificate and client_ca_pem. The verified identity reaches the site's pipelines as ${client_cert.subject}, .common_name, .sans, .issuer, .serial, .fingerprint and .not_after"
        constraints one_of: [:off, :optional, :required]
      end

      argument :client_ca_pem, :string do
        description "PEM bundle of the CA certificates a client certificate must chain to"
      end

      argument :max_concurrent_connections, :integer do
        description "Most client connections this site holds open at once, per node (min 1). Null clears it (the tenant's quota still applies); omitted keeps it. Over it: 503, or GOAWAY on HTTP/2."
        constraints min: 1
      end

      argument :upstream_pool_size, :integer do
        description "Upstream HTTP/1.1 connections (1-#{Defaults.reverse_site_upstream_pool_size_max()}); null: #{Defaults.reverse_site_upstream_pool_size()}"
        constraints min: 1, max: Defaults.reverse_site_upstream_pool_size_max()
      end

      argument :upstream_http2_connections, :integer do
        description "Upstream HTTP/2 connections (1-#{Defaults.reverse_site_upstream_http2_connections_max()}); null: tenant's"
        constraints min: 1, max: Defaults.reverse_site_upstream_http2_connections_max()
      end

      argument :sign_in, :atom do
        description "Whether callers sign in: open (no one does), optional (a caller may; a request without a credential goes on anonymous) or required (a request without one that signs in is answered 401). Under both, a credential that does not sign in is answered 401. How: sign_in_methods. Changing it needs the client_auth licensed feature"
        constraints one_of: [:open, :optional, :required]
      end

      argument :api_key_header, :string do
        description "The request header the API key is read from, lower case (max 100 characters). Send null or an empty string to read Authorization: Bearer <key>; leave it out to keep the current value. Changing it needs the client_auth licensed feature"
      end

      argument :sign_in_methods, {:array, :atom} do
        description "How callers sign in under optional and required: any of api_key (a proxy user's API key), jwt (a token from one of trusted_issuer_ids), tenant_token (an access token from the tenant's own token endpoint, minted for this site), client_certificate (a proxy user's registered client certificate, asked for in the TLS handshake) and client_address (an IP address reserved to a proxy user that signs in by address; only when the request presents no other credential, and only the connection's own address: behind a load balancer it is the balancer's). Default [api_key]. Changing it needs the client_auth licensed feature"

        constraints items: [
                      one_of: [
                        :api_key,
                        :jwt,
                        :tenant_token,
                        :client_certificate,
                        :client_address
                      ]
                    ]
      end

      argument :trusted_issuer_ids, {:array, :uuid} do
        description "The trusted issuers (list_trusted_issuers) whose tokens sign callers in, for the jwt method; the whole list. Changing it needs the client_auth licensed feature"
      end

      argument :pass_token_upstream, :boolean do
        description "Whether a jwt that signed a caller in goes on upstream in Authorization, for one that checks it (default false: removed). Changing it needs the client_auth licensed feature"
      end

      argument :default_usage_plan_id, :uuid do
        description "The usage plan (list_usage_plans) of a caller that signs in with no plan of its own; null for none. Setting one needs the client_auth licensed feature"
      end

      argument :anonymous_usage_plan_id, :uuid do
        description "The usage plan of a caller that does not sign in, counted by its address; only where sign_in is optional; null for none. Setting one needs the client_auth licensed feature"
      end

      argument :rate_limit_fields, :boolean do
        description "Whether responses carry RateLimit-Policy and RateLimit fields for callers with a usage plan. Default false. Turning it on needs the client_auth licensed feature"
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          attrs =
            input.arguments
            |> Map.take([
              :name,
              :hostnames,
              :upstream_scheme,
              :upstream_host,
              :upstream_port,
              :enabled,
              :host_header_policy,
              :forward_headers,
              :send_traceparent,
              :send_request_start,
              :send_server_timing,
              :server_certificate_id,
              :max_concurrent_connections,
              :upstream_pool_size,
              :upstream_http2_connections,
              :client_certificate,
              :client_ca_pem,
              :sign_in,
              :sign_in_methods,
              :api_key_header,
              :trusted_issuer_ids,
              :pass_token_upstream,
              :default_usage_plan_id,
              :anonymous_usage_plan_id,
              :rate_limit_fields
            ])
            |> Map.reject(fn {_k, v} -> is_nil(v) end)
            |> keep_explicit_cap_nil(input.arguments)
            |> keep_explicit_key_header_nil(input.arguments)
            |> keep_explicit_nil(
              [
                :default_usage_plan_id,
                :anonymous_usage_plan_id,
                :upstream_pool_size,
                :upstream_http2_connections
              ],
              input.arguments
            )
            |> clear_upstream_on_explicit_nil(input.arguments)

          case Ash.get(ReverseSite, input.arguments[:reverse_site_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Reverse site not found"}

            {:ok, site} ->
              with :ok <- require_client_auth_license(attrs, site) do
                case Ash.update(site, attrs, Keyword.put(opts, :action, :update)) do
                  {:ok, updated} ->
                    {:ok,
                     updated
                     |> load_hostnames(opts)
                     |> format_site()
                     |> with_off_note(tenant_id)}

                  {:error, error} ->
                    Logger.error("Failed to update reverse site: #{inspect(error)}")
                    {:error, "Failed to update reverse site: #{ErrorMessage.detailed(error)}"}
                end
              end

            {:error, error} ->
              Logger.error("Failed to get reverse site: #{inspect(error)}")
              {:error, "Failed to get reverse site: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in update_reverse_site: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_reverse_site, :map do
      description "Delete a reverse-proxy site. Recorded exchanges keep the deleted site's id, which no longer resolves."

      argument :reverse_site_id, :string do
        description "UUID of the reverse site to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          # Unlike every write tool above, this one is NOT gated by the
          # reverse_proxy licence: ReverseSite's own destroy action carries
          # no FeatureLicensed validation (see that resource's policy
          # block) — deleting a site moves the tenant toward the free-tier
          # default and must stay possible after a licence lapse.
          case Ash.get(ReverseSite, input.arguments[:reverse_site_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Reverse site not found"}

            {:ok, site} ->
              case Ash.destroy(site, opts) do
                :ok ->
                  {:ok, %{deleted: true, reverse_site_id: input.arguments[:reverse_site_id]}}

                {:error, error} ->
                  Logger.error("Failed to delete reverse site: #{inspect(error)}")
                  {:error, "Failed to delete reverse site: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get reverse site: #{inspect(error)}")
              {:error, "Failed to get reverse site: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_reverse_site: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    # --- Server Certificates ---

    action :list_server_certificates, :map do
      description "List reverse-proxy server certificates (metadata only, never key material). Requires the reverse_proxy licensed feature."

      run fn _input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            ServerCertificate
            |> sort(inserted_at: :desc)

          with :ok <- require_reverse_proxy_license(),
               {:ok, certs} <- Ash.read(query, opts) do
            {:ok,
             %{
               server_certificates: Enum.map(certs, &format_server_certificate/1),
               count: length(certs)
             }}
          else
            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              Logger.error("Failed to list server certificates: #{inspect(error)}")
              {:error, "Failed to list server certificates: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_server_certificates: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_server_certificate, :map do
      description "Get a server certificate by ID (metadata only, never key material). Requires the reverse_proxy licensed feature."

      argument :certificate_id, :string do
        description "UUID of the server certificate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          with :ok <- require_reverse_proxy_license(),
               {:ok, found} <-
                 Ash.get(ServerCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            case found do
              nil -> {:error, "Server certificate not found"}
              cert -> {:ok, format_server_certificate(cert)}
            end
          else
            {:error, message} when is_binary(message) ->
              {:error, message}

            {:error, error} ->
              Logger.error("Failed to get server certificate: #{inspect(error)}")
              {:error, "Failed to get server certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_server_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :upload_server_certificate, :map do
      description """
      Upload a TLS server certificate for reverse-proxy sites.

      The private key (key_pem) is write-only: it is encrypted at rest and
      never returned by any tool. Certificate material is immutable — upload
      a new certificate to rotate. Requires the reverse_proxy licensed feature.
      """

      argument :name, :string do
        description "Display name for the certificate"
        allow_nil? false
      end

      argument :cert_pem, :string do
        description "PEM-encoded leaf certificate"
        allow_nil? false
      end

      argument :chain_pem, :string do
        description "PEM-encoded intermediate chain (optional, may contain multiple blocks)"
      end

      argument :key_pem, :string do
        description "PEM-encoded private key for the leaf certificate (write-only, never returned)"
        allow_nil? false
        sensitive? true
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          with :ok <- require_reverse_proxy_license() do
            attrs =
              input.arguments
              |> Map.take([:name, :cert_pem, :chain_pem, :key_pem])
              |> Map.reject(fn {_k, v} -> is_nil(v) end)

            case Ash.create(ServerCertificate, attrs, opts) do
              {:ok, cert} ->
                {:ok, format_server_certificate(cert)}

              {:error, error} ->
                Logger.error("Failed to upload server certificate: #{inspect(error)}")
                {:error, "Failed to upload server certificate: #{inspect(error)}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in upload_server_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :generate_server_certificate, :map do
      description """
      Generate a TLS server certificate for reverse-proxy sites by minting it
      from the tenant's own certificate authority (no upload required).

      Requires the tenant to have an active CA. The resulting certificate is
      only trusted by clients that already trust that CA (typically internal
      callers that trust it for interception) — public hostnames still need an
      uploaded, publicly-trusted certificate. The generated private key is
      encrypted at rest and never returned. Requires the reverse_proxy
      licensed feature.
      """

      argument :name, :string do
        description "Display name for the certificate"
        allow_nil? false
      end

      argument :subjects, {:array, :string} do
        description "DNS names to cover (exact or a single leading *. wildcard label); the first also becomes the Common Name"
        allow_nil? false
        constraints min_length: 1
      end

      argument :validity_days, :integer do
        description "Requested lifetime in days (default 365, capped at 398 and at the CA's remaining lifetime)"
        constraints min: 1
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          with :ok <- require_reverse_proxy_license() do
            attrs =
              input.arguments
              |> Map.take([:name, :subjects, :validity_days])
              |> Map.reject(fn {_k, v} -> is_nil(v) end)

            case Ash.create(
                   ServerCertificate,
                   attrs,
                   Keyword.put(opts, :action, :generate_from_tenant_ca)
                 ) do
              {:ok, cert} ->
                {:ok, format_server_certificate(cert)}

              {:error, error} ->
                Logger.error("Failed to generate server certificate: #{inspect(error)}")
                {:error, "Failed to generate server certificate: #{inspect(error)}"}
            end
          end
        rescue
          error ->
            Logger.error("Error in generate_server_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_server_certificate, :map do
      description "Delete a server certificate (refused while referenced by a reverse site)."

      argument :certificate_id, :string do
        description "UUID of the server certificate to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          # Deliberately NOT gated by require_reverse_proxy_license/0 (unlike
          # every other tool in this module): deleting a certificate moves
          # the tenant toward the free-tier default (no server
          # certificates) and must stay possible after a licence lapse —
          # see AlterneraProxy.SSL.ServerCertificate's policy block and
          # TenantDeletion's `server_certificates` blocker. The tenant_admin
          # role requirement (enforced by this module's `policies do ... end`)
          # is unchanged.
          case Ash.get(ServerCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Server certificate not found"}

            {:ok, cert} ->
              case Ash.destroy(cert, opts) do
                :ok ->
                  {:ok, %{deleted: true, certificate_id: input.arguments[:certificate_id]}}

                {:error, error} ->
                  Logger.error("Failed to delete server certificate: #{inspect(error)}")
                  {:error, "Failed to delete server certificate: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get server certificate: #{inspect(error)}")
              {:error, "Failed to get server certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_server_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reads: any authenticated role
    policy action([
             :list_reverse_sites,
             :get_reverse_site,
             :list_server_certificates,
             :get_server_certificate
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end

    # Writes: tenant_admin
    policy action([
             :create_reverse_site,
             :update_reverse_site,
             :delete_reverse_site,
             :upload_server_certificate,
             :generate_server_certificate,
             :delete_server_certificate
           ]) do
      authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end
  end

  # Shared helpers

  defp extract_context(context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant

    unless tenant_id do
      raise "Tenant context required"
    end

    {actor, tenant_id, [actor: actor, tenant: tenant_id, authorize?: false]}
  end

  defp get_opts(opts), do: Keyword.put(opts, :error?, false)

  @off_note "The tenant's reverse proxy is off: no site is served (a request gets 421) " <>
              "until it is turned on with update_tenant_reverse_proxy."

  # The tenant's own serving switch beside its sites: a site the tenant does
  # not serve reads `enabled: true` and answers 421, with nothing else to
  # say why.
  defp with_tenant_switch(answer, tenant_id) do
    case reverse_proxy_enabled(tenant_id) do
      {:ok, true} -> Map.put(answer, :reverse_proxy_enabled, true)
      {:ok, false} -> Map.merge(answer, %{reverse_proxy_enabled: false, note: @off_note})
      :error -> answer
    end
  end

  # A site just written, with the note when the tenant serves none.
  defp with_off_note(site, tenant_id) do
    case reverse_proxy_enabled(tenant_id) do
      {:ok, false} -> Map.put(site, :note, @off_note)
      _ -> site
    end
  end

  defp reverse_proxy_enabled(tenant_id) do
    case Ash.get(AlterneraProxy.Accounts.Tenant, tenant_id, authorize?: false) do
      {:ok, tenant} ->
        {:ok, tenant.reverse_proxy_enabled == true}

      {:error, error} ->
        Logger.warning(
          "Reverse site tools: tenant #{tenant_id}'s reverse proxy switch not read: " <>
            inspect(error)
        )

        :error
    end
  end

  # ReverseSite writes are licensing-gated inside the resource action itself
  # (FeatureLicensed validation), which runs even with authorize?: false.
  # ServerCertificate's gate is policy-only and the MCP tools run without
  # authorization, so every server-certificate tool enforces it explicitly
  # here (contracts/server_certificates_api.md: 403 feature_not_licensed).
  defp require_reverse_proxy_license do
    if AlterneraProxy.Licensing.feature_enabled?(:reverse_proxy) do
      :ok
    else
      Logger.warning(
        "Refused server certificate tool call via MCP: :reverse_proxy feature not licensed"
      )

      {:error,
       "feature_not_licensed: the reverse_proxy feature is not licensed for this installation"}
    end
  end

  # ReverseSite's client_auth gate on its sign-in attributes is a policy,
  # and these tools run with authorize?: false, so it is enforced here. Only
  # a change to a non-default value is refused: setting a site back to open
  # (or the header back to nil) stays free, as does resending the stored
  # value. `site` is nil on create, where the default is the comparison.
  @client_auth_attributes [
    :sign_in,
    :sign_in_methods,
    :api_key_header,
    :trusted_issuer_ids,
    :pass_token_upstream,
    :default_usage_plan_id,
    :anonymous_usage_plan_id,
    :rate_limit_fields
  ]

  defp require_client_auth_license(attrs, site) do
    licensed? = AlterneraProxy.Licensing.feature_enabled?(:client_auth)

    gated =
      Enum.filter(@client_auth_attributes, fn attr ->
        Map.has_key?(attrs, attr) and
          AlterneraProxy.Licensing.sets_non_default?(ReverseSite, attr, attrs[attr]) and
          (is_nil(site) or Map.get(site, attr) != attrs[attr])
      end)

    if licensed? or gated == [] do
      :ok
    else
      Logger.warning(
        "Refused reverse site #{(site && site.id) || "create"} via MCP: setting #{Enum.join(gated, ", ")} needs the :client_auth feature, which is not licensed"
      )

      {:error,
       "feature_not_licensed: the client_auth feature is not licensed for this installation"}
    end
  end

  # The :hostnames aggregate is not loaded on freshly written records.
  defp load_hostnames(site, opts) do
    case Ash.load(site, :hostnames, opts) do
      {:ok, loaded} ->
        loaded

      {:error, error} ->
        Logger.error("Failed to load hostnames for reverse site #{site.id}: #{inspect(error)}")
        site
    end
  end

  # Formatters

  defp format_site(site) do
    %{
      id: site.id,
      name: site.name,
      enabled: site.enabled,
      hostnames: format_hostnames(site.hostnames),
      upstream_scheme: site.upstream_scheme,
      upstream_host: site.upstream_host,
      upstream_port: site.upstream_port,
      answer_only: is_nil(site.upstream_host),
      host_header_policy: site.host_header_policy,
      forward_headers: site.forward_headers,
      send_traceparent: site.send_traceparent,
      send_request_start: site.send_request_start,
      send_server_timing: site.send_server_timing,
      server_certificate_id: site.server_certificate_id,
      max_concurrent_connections: site.max_concurrent_connections,
      upstream_pool_size: site.upstream_pool_size,
      upstream_http2_connections: site.upstream_http2_connections,
      client_certificate: site.client_certificate,
      client_ca_pem: site.client_ca_pem,
      sign_in: site.sign_in,
      sign_in_methods: site.sign_in_methods,
      api_key_header: site.api_key_header,
      trusted_issuer_ids: site.trusted_issuer_ids,
      pass_token_upstream: site.pass_token_upstream,
      default_usage_plan_id: site.default_usage_plan_id,
      anonymous_usage_plan_id: site.anonymous_usage_plan_id,
      rate_limit_fields: site.rate_limit_fields,
      inserted_at: site.inserted_at,
      updated_at: site.updated_at
    }
  end

  # A null sent for the cap is a write (clear it); an omitted argument is
  # absent from the map and leaves the stored value alone.
  defp keep_explicit_cap_nil(attrs, arguments) do
    if Map.has_key?(arguments, :max_concurrent_connections) and
         is_nil(arguments.max_concurrent_connections) do
      Map.put(attrs, :max_concurrent_connections, nil)
    else
      attrs
    end
  end

  # A null or empty key header is a write back to the default
  # (Authorization: Bearer); an omitted argument keeps the stored header.
  # A null sent for a plan clears it; one left out keeps the current plan.
  defp keep_explicit_nil(attrs, keys, arguments) do
    Enum.reduce(keys, attrs, fn key, attrs ->
      if Map.has_key?(arguments, key) and is_nil(arguments[key]),
        do: Map.put(attrs, key, nil),
        else: attrs
    end)
  end

  defp keep_explicit_key_header_nil(attrs, arguments) do
    if Map.has_key?(arguments, :api_key_header) and arguments.api_key_header in [nil, ""] do
      Map.put(attrs, :api_key_header, nil)
    else
      attrs
    end
  end

  # A null sent for the host removes the upstream: the scheme and port go
  # with it, since the three are set together or not at all.
  defp clear_upstream_on_explicit_nil(attrs, arguments) do
    if Map.has_key?(arguments, :upstream_host) and is_nil(arguments.upstream_host) do
      Map.merge(attrs, %{upstream_scheme: nil, upstream_host: nil, upstream_port: nil})
    else
      attrs
    end
  end

  defp format_hostnames(%Ash.NotLoaded{}), do: nil
  defp format_hostnames(hostnames) when is_list(hostnames), do: hostnames

  # Metadata only — NEVER cert key material (key_pem / key_pem_encrypted).
  defp format_server_certificate(cert) do
    %{
      id: cert.id,
      name: cert.name,
      source: cert.source,
      subjects: cert.subjects,
      not_before: cert.not_before,
      not_after: cert.not_after,
      fingerprint_sha256: cert.fingerprint_sha256,
      inserted_at: cert.inserted_at,
      updated_at: cert.updated_at
    }
  end
end
