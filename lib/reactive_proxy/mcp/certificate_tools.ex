defmodule ReactiveProxy.Mcp.CertificateTools do
  @moduledoc """
  MCP tools for managing tenant SSL certificates and upstream CA certificates.
  Also includes super admin tenant management tools.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxy.SSL.UpstreamCaCertificate
  alias ReactiveProxy.SSL.UpstreamClientCertificate
  require Ash.Query
  require Logger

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
              Logger.error("Failed to list tenant certificates: #{inspect(error)}")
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
              Logger.error("Failed to get certificate: #{inspect(error)}")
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
                  Logger.error("Failed to activate certificate: #{inspect(error)}")
                  {:error, "Failed to activate: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get certificate: #{inspect(error)}")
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
                  Logger.error("Failed to deactivate certificate: #{inspect(error)}")
                  {:error, "Failed to deactivate: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get certificate: #{inspect(error)}")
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
                  Logger.error("Failed to delete certificate: #{inspect(error)}")
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get certificate: #{inspect(error)}")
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
              Logger.error("Failed to list upstream CA certs: #{inspect(error)}")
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

      argument :cert_pem, :string do
        description "PEM-encoded certificate content"
        allow_nil? false
      end

      run fn input, context ->
        try do
          {_actor, tenant_id, opts} = extract_context(context)

          attrs =
            %{
              tenant_id: tenant_id,
              name: input.arguments[:name],
              description: input.arguments[:description],
              cert_pem: input.arguments[:cert_pem]
            }
            |> Map.reject(fn {_k, v} -> is_nil(v) end)

          case Ash.create(UpstreamCaCertificate, attrs, opts) do
            {:ok, cert} ->
              {:ok, format_upstream_cert(cert)}

            {:error, error} ->
              Logger.error("Failed to create upstream CA cert: #{inspect(error)}")
              {:error, "Failed to create: #{inspect(error)}"}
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
                  Logger.error("Failed to delete upstream CA cert: #{inspect(error)}")
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get certificate: #{inspect(error)}")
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
              Logger.error("Failed to list upstream client certs: #{inspect(error)}")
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
        single-level "*.example.com" wildcards. At least one entry required.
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
              Logger.error("Failed to create upstream client cert: #{inspect(error)}")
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
                  Logger.error("Failed to delete upstream client cert: #{inspect(error)}")
                  {:error, "Failed to delete: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get upstream client cert: #{inspect(error)}")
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
              Logger.error("Failed to list tenants: #{inspect(error)}")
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
              Logger.error("Failed to create tenant: #{inspect(error)}")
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
      description "Delete a tenant. Requires super_admin role. This is destructive."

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
                  Logger.error("Failed to delete tenant: #{inspect(error)}")
                  {:error, "Failed to delete tenant: #{inspect(error)}"}
              end

            {:error, error} ->
              Logger.error("Failed to get tenant: #{inspect(error)}")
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
             :list_upstream_client_certs
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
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
             :deactivate_upstream_client_cert
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
    end

    # Super admin only
    policy action([:list_tenants, :create_tenant, :delete_tenant]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole, roles: [:super_admin]}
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

  # Shared activate/deactivate body for upstream client certificates.
  defp run_client_cert_update(input, context, action) do
    try do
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
              Logger.error("Failed to #{action} upstream client cert: #{inspect(error)}")
              {:error, "Failed to #{action}: #{inspect(error)}"}
          end

        {:error, error} ->
          Logger.error("Failed to get upstream client cert: #{inspect(error)}")
          {:error, "Failed to get certificate: #{inspect(error)}"}
      end
    rescue
      error ->
        Logger.error("Error in #{action}_upstream_client_cert: #{Exception.message(error)}")
        {:error, "Error: #{Exception.message(error)}"}
    end
  end

  # Renders an Ash error as "<code>: <message>" lines, where <code> is the
  # snake_cased error module (invalid_pem, wrong_password, ...) — the same
  # codes the JSON:API contract exposes. Messages come from Exception.message,
  # so key material and passwords (kept out of the typed SSL errors by
  # construction) are never reflected.
  defp describe_error(%{errors: errors}) when is_list(errors) do
    Enum.map_join(errors, "; ", &describe_error/1)
  end

  defp describe_error(%module{} = error) when is_exception(error) do
    code = module |> Module.split() |> List.last() |> Macro.underscore()
    "#{code}: #{Exception.message(error)}"
  end

  defp describe_error(other), do: inspect(other)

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

  defp format_upstream_cert(cert) do
    %{
      id: cert.id,
      name: cert.name,
      description: cert.description,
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
