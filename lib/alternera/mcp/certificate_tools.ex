defmodule Alternera.Mcp.CertificateTools do
  @moduledoc """
  MCP tools for managing tenant SSL certificates and upstream CA certificates.
  Also includes super admin tenant management tools.
  """

  use Ash.Resource, domain: Alternera.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.Tenant
  alias Alternera.ErrorMessage
  alias Alternera.Licensing.FeatureNotLicensed
  alias Alternera.SSL.CertificateExtractor
  alias Alternera.SSL.ProxyClientCertificate
  alias Alternera.SSL.TenantCertificate
  alias Alternera.SSL.UpstreamCaCertificate
  alias Alternera.SSL.UpstreamClientCertificate
  require Ash.Query
  require Logger

  alias Alternera.Mcp.ErrorLog

  actions do
    # --- Tenant Certificates ---

    action :list_tenant_certificates, :map do
      description "List SSL certificates for the current tenant."

      run fn _input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            TenantCertificate
            |> filter(tenant_id == ^tenant_id)
            |> sort(inserted_at: :desc)

          case Ash.read(query, opts) do
            {:ok, certs} ->
              {:ok, %{certificates: Enum.map(certs, &format_tenant_cert/1), count: length(certs)}}

            {:error, error} ->
              ErrorLog.log("list tenant certificates", error)
              {:error, "Failed to list certificates: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_tenant_certificates: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :get_tenant_certificate, :map do
      description "Get a specific tenant certificate by ID."

      argument :certificate_id, :string do
        description "UUID of the certificate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              {:ok, format_tenant_cert_full(cert)}

            {:error, error} ->
              ErrorLog.log("get certificate", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in get_tenant_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :activate_tenant_certificate, :map do
      description "Activate a tenant certificate (deactivates any currently active one)."

      argument :certificate_id, :string do
        description "UUID of the certificate to activate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.update(cert, %{}, Keyword.put(opts, :action, :activate)) do
                {:ok, updated} ->
                  {:ok, format_tenant_cert(updated)}

                {:error, error} ->
                  ErrorLog.log("activate certificate", error)
                  {:error, "Failed to activate: #{describe_error(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get certificate", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in activate_tenant_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :deactivate_tenant_certificate, :map do
      description "Deactivate a tenant certificate."

      argument :certificate_id, :string do
        description "UUID of the certificate to deactivate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.update(cert, %{}, Keyword.put(opts, :action, :deactivate)) do
                {:ok, updated} ->
                  {:ok, format_tenant_cert(updated)}

                {:error, error} ->
                  ErrorLog.log("deactivate certificate", error)
                  {:error, "Failed to deactivate: #{describe_error(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get certificate", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in deactivate_tenant_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_tenant_certificate, :map do
      description "Delete a tenant certificate."

      argument :certificate_id, :string do
        description "UUID of the certificate to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.destroy(cert, opts) do
                :ok ->
                  {:ok, %{deleted: true, certificate_id: input.arguments[:certificate_id]}}

                {:error, error} ->
                  ErrorLog.log("delete certificate", error)
                  # Renders the refusal to delete an ACTIVE certificate as the
                  # sentence the operator needs ("deactivate the certificate
                  # before deleting it"), not an inspected Ash error struct.
                  {:error, "Failed to delete: #{describe_error(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get certificate", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_tenant_certificate: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    # --- Upstream CA Certificates ---

    action :list_upstream_ca_certs, :map do
      description "List upstream CA certificates for the current tenant."

      run fn _input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            UpstreamCaCertificate
            |> filter(tenant_id == ^tenant_id)
            |> sort(inserted_at: :desc)

          case Ash.read(query, opts) do
            {:ok, certs} ->
              {:ok,
               %{
                 upstream_ca_certificates: Enum.map(certs, &format_upstream_cert/1),
                 count: length(certs)
               }}

            {:error, error} ->
              ErrorLog.log("list upstream CA certs", error)
              {:error, "Failed to list upstream CA certificates: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_upstream_ca_certs: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_upstream_ca_cert, :map do
      description """
      Add an upstream CA certificate for verifying upstream server certificates.

      Provide the PEM-encoded certificate content.
      """

      argument :name, :string do
        description "Name for the certificate"
        allow_nil? false
      end

      argument :description, :string, description: "Optional description"

      argument :pinned_host, :string do
        description "Optional host to accept this certificate for when it is the upstream's " <>
                      "own certificate rather than a CA. Leave it empty for a CA (a CA " <>
                      "stored with a host signs for that host only), or for a " <>
                      "certificate that is accepted only for a host its own names cover."
      end

      argument :cert_pem, :string do
        description "PEM-encoded certificate content"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)
          cert_pem = input.arguments[:cert_pem]

          # The resource stores the subject, validity and fingerprint the
          # caller derives (the SSL Verification tab does the same), so a
          # create with the PEM alone is refused for missing attributes.
          with {:ok, cert_info} <- CertificateExtractor.extract_from_pem(cert_pem),
               attrs =
                 %{
                   tenant_id: tenant_id,
                   name: input.arguments[:name],
                   description: input.arguments[:description],
                   pinned_host: input.arguments[:pinned_host],
                   cert_pem: cert_pem,
                   subject: cert_info.subject,
                   issuer: cert_info.issuer,
                   serial_number: cert_info.serial_number,
                   valid_from: cert_info.valid_from,
                   valid_until: cert_info.valid_until,
                   fingerprint_sha256: cert_info.fingerprint_sha256,
                   key_type: cert_info[:key_type],
                   key_size: cert_info[:key_size]
                 }
                 |> Map.reject(fn {_k, v} -> is_nil(v) end),
               {:ok, cert} <- Ash.create(UpstreamCaCertificate, attrs, opts) do
            {:ok, format_upstream_cert(cert)}
          else
            {:error, reason} when is_binary(reason) ->
              Logger.error("create upstream CA cert: #{reason}")
              {:error, "Failed to create: #{reason}"}

            {:error, error} ->
              ErrorLog.log("create upstream CA cert", error)
              {:error, "Failed to create: #{ErrorMessage.detailed(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_upstream_ca_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_upstream_ca_cert, :map do
      description "Delete an upstream CA certificate."

      argument :certificate_id, :string do
        description "UUID of the upstream CA certificate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(UpstreamCaCertificate, input.arguments[:certificate_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.destroy(cert, opts) do
                :ok ->
                  {:ok, %{deleted: true, certificate_id: input.arguments[:certificate_id]}}

                {:error, error} ->
                  ErrorLog.log("delete upstream CA cert", error)
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get certificate", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_upstream_ca_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    # --- Upstream Client Certificates (mTLS identities, feature 028) ---

    action :list_upstream_client_certs, :map do
      description "List upstream mTLS client certificates for the current tenant."

      run fn _input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            UpstreamClientCertificate
            |> sort(inserted_at: :desc)

          case Ash.read(query, Keyword.put(opts, :tenant, tenant_id)) do
            {:ok, certs} ->
              {:ok,
               %{
                 upstream_client_certificates: Enum.map(certs, &format_client_cert/1),
                 count: length(certs)
               }}

            {:error, error} ->
              ErrorLog.log("list upstream client certs", error)
              {:error, "Failed to list upstream client certificates: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_upstream_client_certs: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_upstream_client_cert, :map do
      description """
      Upload an upstream mTLS client identity (leaf certificate + optional
      intermediate chain + private key) presented to upstream servers whose
      host matches one of host_patterns.

      The private key is write-only: it is validated against the leaf,
      encrypted at rest, and never returned by any tool or API.
      """

      argument :name, :string do
        description "Name for the certificate"
        allow_nil? false
      end

      argument :description, :string, description: "Optional description"

      argument :cert_pem, :string do
        description "PEM-encoded leaf certificate"
        allow_nil? false
      end

      argument :chain_pem, :string do
        description "Optional PEM-encoded intermediate chain"
        allow_nil? true
      end

      argument :key_pem, :string do
        description """
        PEM-encoded private key for the leaf — plaintext, traditional
        encrypted PEM, or PKCS#8 PBES2 (PBKDF2). Write-only.
        """

        allow_nil? false
        sensitive? true
      end

      argument :key_password, :string do
        description "Password for an encrypted key_pem. Ignored for plaintext keys."
        allow_nil? true
        sensitive? true
      end

      argument :host_patterns, {:array, :string} do
        description """
        Upstream hosts this identity applies to: exact hostnames or
        "*.example.com" patterns, which match every host below example.com
        at any depth but not example.com itself. At least one entry required.
        """

        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          params =
            %{
              name: input.arguments[:name],
              description: input.arguments[:description],
              cert_pem: input.arguments[:cert_pem],
              chain_pem: input.arguments[:chain_pem],
              key_pem: input.arguments[:key_pem],
              key_password: input.arguments[:key_password],
              host_patterns: input.arguments[:host_patterns]
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(
                 UpstreamClientCertificate,
                 params,
                 Keyword.put(opts, :tenant, tenant_id)
               ) do
            {:ok, cert} ->
              {:ok, format_client_cert(cert)}

            {:error, error} ->
              # inspect/1 is safe here: the typed SSL errors carry no key
              # material, and sensitive changeset arguments are redacted.
              ErrorLog.log("create upstream client cert", error)
              {:error, "Failed to create: #{describe_error(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_upstream_client_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_upstream_client_cert, :map do
      description "Delete an upstream mTLS client certificate."

      argument :certificate_id, :string do
        description "UUID of the upstream client certificate"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)
          opts = Keyword.put(opts, :tenant, tenant_id)

          case Ash.get(
                 UpstreamClientCertificate,
                 input.arguments[:certificate_id],
                 get_opts(opts)
               ) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.destroy(cert, opts) do
                :ok ->
                  {:ok, %{deleted: true, certificate_id: input.arguments[:certificate_id]}}

                {:error, error} ->
                  ErrorLog.log("delete upstream client cert", error)
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get upstream client cert", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_upstream_client_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :activate_upstream_client_cert, :map do
      description "Activate an upstream mTLS client certificate (include it in dial-path selection)."

      argument :certificate_id, :string do
        description "UUID of the upstream client certificate"
        allow_nil? false
      end

      run fn input, context ->
        run_client_cert_update(input, context, :activate)
      end
    end

    action :deactivate_upstream_client_cert, :map do
      description "Deactivate an upstream mTLS client certificate (exclude it from dial-path selection)."

      argument :certificate_id, :string do
        description "UUID of the upstream client certificate"
        allow_nil? false
      end

      run fn input, context ->
        run_client_cert_update(input, context, :deactivate)
      end
    end

    # --- Proxy Client Certificates (secure forward-proxy ingress, feature 029) ---

    action :list_proxy_client_certs, :map do
      description "List proxy-ingress client certificate registrations for the current tenant."

      run fn _input, context ->
        try do
          {_actor, _tenant_id, opts} = extract_context(context)

          import Ash.Query

          query =
            ProxyClientCertificate
            |> sort(inserted_at: :desc)

          case Ash.read(query, opts) do
            {:ok, certs} ->
              {:ok,
               %{
                 proxy_client_certificates: Enum.map(certs, &format_proxy_client_cert/1),
                 count: length(certs)
               }}

            {:error, error} ->
              ErrorLog.log("list proxy client certs", error)
              {:error, "Failed to list proxy client certificates: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_proxy_client_certs: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_proxy_client_cert, :map do
      description """
      Register a client certificate for cert-based authentication on the
      secure forward-proxy listener. Clients presenting this certificate
      during the TLS handshake authenticate as the bound client.

      Public certificate material only — no private key is ever uploaded.
      The fingerprint is globally unique: one certificate resolves to
      exactly one client.
      """

      argument :name, :string do
        description "Name for the registration"
        allow_nil? false
      end

      argument :description, :string, description: "Optional description"

      argument :cert_pem, :string do
        description "PEM-encoded client certificate (exactly one certificate, public material only)"
        allow_nil? false
      end

      argument :client_id, :string do
        description "UUID of the client this certificate authenticates as"
        allow_nil? false
      end

      run fn input, context ->
        try do
          ensure_secure_ingress_enabled!()
          {_actor, _tenant_id, opts} = extract_context(context)

          params =
            %{
              name: input.arguments[:name],
              description: input.arguments[:description],
              cert_pem: input.arguments[:cert_pem],
              client_id: input.arguments[:client_id]
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(ProxyClientCertificate, params, opts) do
            {:ok, cert} ->
              {:ok, format_proxy_client_cert(cert)}

            {:error, error} ->
              # inspect/1 is safe here: the typed SSL errors carry no key
              # material (there is no key on this resource at all).
              ErrorLog.log("create proxy client cert", error)
              {:error, "Failed to create: #{describe_error(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_proxy_client_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :generate_proxy_client_cert, :map do
      description """
      Generate a proxy-ingress access certificate server-side: an RSA-2048
      key and a self-signed certificate bound to one client, registered
      for cert-based authentication on the secure forward-proxy listener.

      The private key is returned ONCE in this response (private_key_pem)
      and is never stored — if lost, delete the certificate and generate a
      new one. Uploading a certificate (create_proxy_client_cert) remains
      the alternative where the private key never leaves the client.
      """

      argument :name, :string do
        description "Name for the registration (also the certificate CN)"
        allow_nil? false
      end

      argument :description, :string, description: "Optional description"

      argument :client_id, :string do
        description "UUID of the client this certificate authenticates as"
        allow_nil? false
      end

      argument :validity_days, :integer do
        description "Certificate validity in days (1–1095, default 365)"
        allow_nil? true
        constraints min: 1, max: 1095
      end

      run fn input, context ->
        try do
          ensure_secure_ingress_enabled!()
          {_actor, _tenant_id, opts} = extract_context(context)

          params =
            %{
              name: input.arguments[:name],
              description: input.arguments[:description],
              client_id: input.arguments[:client_id],
              validity_days: input.arguments[:validity_days]
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(ProxyClientCertificate, params, Keyword.put(opts, :action, :generate)) do
            {:ok, cert} ->
              {:ok,
               cert
               |> format_proxy_client_cert()
               |> Map.put(:cert_pem, cert.cert_pem)
               |> Map.put(:private_key_pem, cert.__metadata__[:private_key_pem])}

            {:error, error} ->
              # Safe to inspect: generation failures never carry key material
              # (the key exists only in changeset context, which typed SSL
              # errors do not embed).
              ErrorLog.log("generate proxy client cert", error)
              {:error, "Failed to generate: #{describe_error(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in generate_proxy_client_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_proxy_client_cert, :map do
      description "Delete a proxy-ingress client certificate registration."

      argument :certificate_id, :string do
        description "UUID of the proxy client certificate registration"
        allow_nil? false
      end

      run fn input, context ->
        try do
          ensure_secure_ingress_enabled!()
          {_actor, _tenant_id, opts} = extract_context(context)

          case Ash.get(
                 ProxyClientCertificate,
                 input.arguments[:certificate_id],
                 get_opts(opts)
               ) do
            {:ok, nil} ->
              {:error, "Certificate not found"}

            {:ok, cert} ->
              case Ash.destroy(cert, opts) do
                :ok ->
                  {:ok, %{deleted: true, certificate_id: input.arguments[:certificate_id]}}

                {:error, error} ->
                  ErrorLog.log("delete proxy client cert", error)
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get proxy client cert", error)
              {:error, "Failed to get certificate: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_proxy_client_cert: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :activate_proxy_client_cert, :map do
      description "Activate a proxy-ingress client certificate registration (include it in handshake matching)."

      argument :certificate_id, :string do
        description "UUID of the proxy client certificate registration"
        allow_nil? false
      end

      run fn input, context ->
        run_proxy_client_cert_update(input, context, :activate)
      end
    end

    action :deactivate_proxy_client_cert, :map do
      description "Deactivate a proxy-ingress client certificate registration (exclude it from handshake matching)."

      argument :certificate_id, :string do
        description "UUID of the proxy client certificate registration"
        allow_nil? false
      end

      run fn input, context ->
        run_proxy_client_cert_update(input, context, :deactivate)
      end
    end

    # --- Super Admin Tenant Management ---

    action :list_tenants, :map do
      description "List all tenants. Requires super_admin role."

      argument :limit, :integer do
        description "Max results"
        default 100
        constraints max: 1000, min: 1
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          opts = [actor: actor]

          import Ash.Query

          query =
            Tenant
            |> sort(name: :asc)
            |> limit(input.arguments[:limit] || 100)

          case Ash.read(query, opts) do
            {:ok, tenants} ->
              {:ok,
               %{
                 tenants:
                   Enum.map(tenants, fn t ->
                     %{
                       id: t.id,
                       name: t.name,
                       disabled: t.disabled,
                       inserted_at: t.inserted_at,
                       updated_at: t.updated_at
                     }
                   end),
                 count: length(tenants)
               }}

            {:error, error} ->
              ErrorLog.log("list tenants", error)
              {:error, "Failed to list tenants: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in list_tenants: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :create_tenant, :map do
      description "Create a new tenant. Requires super_admin role."

      argument :name, :string do
        description "Tenant name"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          opts = [actor: actor]

          case Ash.create(Tenant, %{name: input.arguments[:name]}, opts) do
            {:ok, tenant} ->
              {:ok, %{id: tenant.id, name: tenant.name, inserted_at: tenant.inserted_at}}

            {:error, error} ->
              ErrorLog.log("create tenant", error)
              {:error, "Failed to create tenant: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in create_tenant: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end

    action :delete_tenant, :map do
      description "Delete a tenant. Requires super_admin role. Destructive: refused unless the tenant is disabled, has no other members, and its content and credentials (environments, variables, tests, pipelines, saved searches, auth profiles, API keys, certificates, reverse sites) were deleted first — the error lists what remains. Clients and all recorded traffic are deleted with the tenant."

      argument :tenant_id, :string do
        description "UUID of the tenant to delete"
        allow_nil? false
      end

      run fn input, context ->
        try do
          actor = Map.get(context, :actor)
          opts = [actor: actor]

          case Ash.get(Tenant, input.arguments[:tenant_id], get_opts(opts)) do
            {:ok, nil} ->
              {:error, "Tenant not found"}

            {:ok, tenant} ->
              case Ash.destroy(tenant, opts) do
                :ok ->
                  {:ok, %{deleted: true, tenant_id: input.arguments[:tenant_id]}}

                {:error, error} ->
                  ErrorLog.log("delete tenant", error)
                  {:error, "Failed to delete tenant: #{describe_error(error)}"}
              end

            {:error, error} ->
              ErrorLog.log("get tenant", error)
              {:error, "Failed to get tenant: #{inspect(error)}"}
          end
        rescue
          error ->
            Logger.error("Error in delete_tenant: #{Exception.message(error)}")
            {:error, "Error: #{Exception.message(error)}"}
        end
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Certificate read: any authenticated role
    policy action([
             :list_tenant_certificates,
             :get_tenant_certificate,
             :list_upstream_ca_certs,
             :list_upstream_client_certs,
             :list_proxy_client_certs
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    # Certificate write: tenant_admin
    policy action([
             :activate_tenant_certificate,
             :deactivate_tenant_certificate,
             :delete_tenant_certificate,
             :create_upstream_ca_cert,
             :delete_upstream_ca_cert,
             :create_upstream_client_cert,
             :delete_upstream_client_cert,
             :activate_upstream_client_cert,
             :deactivate_upstream_client_cert,
             :create_proxy_client_cert,
             :generate_proxy_client_cert,
             :delete_proxy_client_cert,
             :activate_proxy_client_cert,
             :deactivate_proxy_client_cert
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Super admin only
    policy action([:list_tenants, :create_tenant, :delete_tenant]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:super_admin]}
    end
  end

  # Shared helpers

  # Proxy-ingress client certificates are a licensed feature. These MCP tools
  # run with `authorize?: false` (see extract_context/1), so the resource's
  # own `forbid_unless {FeatureEnabled, feature: :secure_ingress}` policy
  # never runs — without this the MCP surface would mint and revoke access
  # certificates on installations where JSON:API correctly answers 403.
  # (AdminTools.ensure_multi_tenant_enabled!/0 is the precedent; the raise is
  # surfaced and logged by each action's rescue clause.)
  defp ensure_secure_ingress_enabled! do
    unless Alternera.Licensing.feature_enabled?(:secure_ingress) do
      Logger.warning("Proxy client certificate MCP action blocked: :secure_ingress not enabled")

      raise FeatureNotLicensed,
        feature: :secure_ingress,
        sentence: "Proxy client certificates require a license"
    end
  end

  defp extract_context(context) do
    actor = Map.get(context, :actor)
    tenant_id = context.tenant

    unless tenant_id do
      raise "Tenant context required"
    end

    {actor, tenant_id, [actor: actor, tenant: tenant_id, authorize?: false]}
  end

  defp get_opts(opts), do: Keyword.put(opts, :error?, false)

  # Shared activate/deactivate body for upstream client certificates.
  defp run_client_cert_update(input, context, action) do
    {_actor, tenant_id, opts} = extract_context(context)
    opts = Keyword.put(opts, :tenant, tenant_id)

    case Ash.get(UpstreamClientCertificate, input.arguments[:certificate_id], get_opts(opts)) do
      {:ok, nil} ->
        {:error, "Certificate not found"}

      {:ok, cert} ->
        case Ash.update(cert, %{}, Keyword.put(opts, :action, action)) do
          {:ok, updated} ->
            {:ok, format_client_cert(updated)}

          {:error, error} ->
            ErrorLog.log("#{action} upstream client cert", error)
            {:error, "Failed to #{action}: #{inspect(error)}"}
        end

      {:error, error} ->
        ErrorLog.log("get upstream client cert", error)
        {:error, "Failed to get certificate: #{inspect(error)}"}
    end
  rescue
    error ->
      Logger.error("Error in #{action}_upstream_client_cert: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # Shared activate/deactivate body for proxy client certificate registrations.
  defp run_proxy_client_cert_update(input, context, action) do
    ensure_secure_ingress_enabled!()
    {_actor, _tenant_id, opts} = extract_context(context)

    case Ash.get(ProxyClientCertificate, input.arguments[:certificate_id], get_opts(opts)) do
      {:ok, nil} ->
        {:error, "Certificate not found"}

      {:ok, cert} ->
        case Ash.update(cert, %{}, Keyword.put(opts, :action, action)) do
          {:ok, updated} ->
            {:ok, format_proxy_client_cert(updated)}

          {:error, error} ->
            ErrorLog.log("#{action} proxy client cert", error)
            {:error, "Failed to #{action}: #{inspect(error)}"}
        end

      {:error, error} ->
        ErrorLog.log("get proxy client cert", error)
        {:error, "Failed to get certificate: #{inspect(error)}"}
    end
  rescue
    error ->
      Logger.error("Error in #{action}_proxy_client_cert: #{Exception.message(error)}")
      {:error, "Error: #{Exception.message(error)}"}
  end

  # Renders an Ash error as "<code>: <message>" lines, where <code> is the
  # snake_cased error module (invalid_pem, wrong_password, ...) — the same
  # codes the JSON:API contract exposes. Messages come from Exception.message,
  # so key material and passwords (kept out of the typed SSL errors by
  # construction) are never reflected.
  # `Alternera.ErrorMessage.detailed/1` is shared with the other error
  # surfaces: each inner error keeps its code (the JSON:API code a client can
  # branch on), while a denial renders as a plain refusal and anything
  # unexpected as a generic sentence — an MCP client must not be handed the
  # policy breakdown, bread crumbs or stacktrace that the toast already hides.
  defp describe_error(error), do: ErrorMessage.detailed(error)

  # Formatters

  defp format_tenant_cert(cert) do
    %{
      id: cert.id,
      name: cert.name,
      description: cert.description,
      active: cert.active,
      cert_type: cert.cert_type,
      valid_from: cert.valid_from,
      valid_until: cert.valid_until,
      fingerprint: cert.fingerprint,
      subject_info: cert.subject_info,
      inserted_at: cert.inserted_at
    }
  end

  defp format_tenant_cert_full(cert) do
    format_tenant_cert(cert)
    |> Map.merge(%{
      issuer_info: cert.issuer_info,
      serial_number: cert.serial_number,
      key_size: cert.key_size,
      validity_days: cert.validity_days,
      ca_cert_pem: cert.ca_cert_pem,
      updated_at: cert.updated_at
    })
  end

  # Upstream client certificate metadata — the same field set as the
  # JSON:API default_fields. NEVER include key_pem_encrypted (or any other
  # key material) here.
  defp format_client_cert(cert) do
    %{
      id: cert.id,
      name: cert.name,
      description: cert.description,
      subject: cert.subject,
      fingerprint_sha256: cert.fingerprint_sha256,
      serial_number: cert.serial_number,
      key_type: cert.key_type,
      host_patterns: cert.host_patterns,
      active: cert.active,
      valid_from: cert.valid_from,
      valid_until: cert.valid_until,
      inserted_at: cert.inserted_at,
      updated_at: cert.updated_at
    }
  end

  # Proxy client certificate registration metadata — the same field set as
  # the JSON:API default_fields. cert_pem (while public material) is bulky
  # and deliberately excluded, mirroring the JSON:API responses.
  defp format_proxy_client_cert(cert) do
    %{
      id: cert.id,
      name: cert.name,
      description: cert.description,
      subject: cert.subject,
      serial_number: cert.serial_number,
      fingerprint_sha256: cert.fingerprint_sha256,
      valid_from: cert.valid_from,
      valid_until: cert.valid_until,
      active: cert.active,
      client_id: cert.client_id,
      inserted_at: cert.inserted_at,
      updated_at: cert.updated_at
    }
  end

  defp format_upstream_cert(cert) do
    %{
      id: cert.id,
      name: cert.name,
      description: cert.description,
      pinned_host: cert.pinned_host,
      subject: cert.subject,
      issuer: cert.issuer,
      valid_from: cert.valid_from,
      valid_until: cert.valid_until,
      fingerprint_sha256: cert.fingerprint_sha256,
      key_type: cert.key_type,
      key_size: cert.key_size,
      inserted_at: cert.inserted_at
    }
  end
end
