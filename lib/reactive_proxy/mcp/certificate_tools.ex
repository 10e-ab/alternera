defmodule ReactiveProxy.Mcp.CertificateTools do
  @moduledoc """
  MCP tools for managing tenant SSL certificates and upstream CA certificates.
  Also includes super admin tenant management tools.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.SSL.TenantCertificate
  alias ReactiveProxy.SSL.UpstreamCaCertificate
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

          case Ash.read(query, read_opts(opts)) do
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

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], opts) do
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

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], opts) do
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

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], opts) do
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

          case Ash.get(TenantCertificate, input.arguments[:certificate_id], opts) do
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

          case Ash.read(query, read_opts(opts)) do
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

          case Ash.get(UpstreamCaCertificate, input.arguments[:certificate_id], opts) do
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

          case Ash.read(query, read_opts(opts)) do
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

          case Ash.get(Tenant, input.arguments[:tenant_id], opts) do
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
             :list_upstream_ca_certs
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
             :delete_upstream_ca_cert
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

    {actor, tenant_id,
     [actor: actor, tenant: tenant_id, authorize?: false, not_found_error?: false]}
  end

  defp read_opts(opts), do: Keyword.delete(opts, :not_found_error?)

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
