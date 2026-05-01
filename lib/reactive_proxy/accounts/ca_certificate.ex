defmodule ReactiveProxy.Accounts.CaCertificate do
  @moduledoc """
  Individual CA certificate storage and metadata.

  Custom CA certificates are stored on the filesystem with metadata in the database.
  Certificate files are located at: priv/ssl/tenants/{tenant_id}/ca_certs/{cert_id}.pem
  """

  use Ash.Resource,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias ReactiveProxy.PubSub
  alias ReactiveProxy.SSL.CertificateParser

  postgres do
    table "ca_certificates"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    define :create, args: [:tenant_id, :name, :certificate_pem]
    define :read
    define :update
    define :destroy
    define :for_tenant, args: [:tenant_id]
    define :expiring_soon, args: [:tenant_id, {:optional, :days_threshold}]
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tenant_id, :name]

      argument :certificate_pem, :string do
        allow_nil? false
      end

      change fn changeset, _context ->
        pem = Ash.Changeset.get_argument(changeset, :certificate_pem)
        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

        # Parse certificate to extract metadata
        case CertificateParser.parse_pem(pem) do
          {:ok, metadata} ->
            # Generate file path
            cert_id = Ash.UUID.generate()
            file_path = build_certificate_path(tenant_id, cert_id)

            # Ensure directory exists
            file_path
            |> Path.dirname()
            |> File.mkdir_p!()

            # Write PEM to filesystem
            case File.write(file_path, pem) do
              :ok ->
                changeset
                |> Ash.Changeset.force_change_attribute(:id, cert_id)
                |> Ash.Changeset.change_attribute(:certificate_file_path, file_path)
                |> Ash.Changeset.change_attribute(:subject, metadata.subject)
                |> Ash.Changeset.change_attribute(:issuer, metadata.issuer)
                |> Ash.Changeset.change_attribute(:valid_from, metadata.valid_from)
                |> Ash.Changeset.change_attribute(:valid_until, metadata.valid_until)
                |> Ash.Changeset.change_attribute(
                  :fingerprint_sha256,
                  metadata.fingerprint_sha256
                )
                |> Ash.Changeset.change_attribute(:serial_number, metadata.serial_number)
                |> Ash.Changeset.change_attribute(:key_type, metadata.key_type)
                |> Ash.Changeset.change_attribute(:key_size, metadata.key_size)
                |> broadcast_ssl_update()

              {:error, reason} ->
                Ash.Changeset.add_error(changeset,
                  field: :certificate_pem,
                  message: "Failed to write certificate file: #{inspect(reason)}"
                )
            end

          {:error, reason} ->
            Ash.Changeset.add_error(changeset,
              field: :certificate_pem,
              message: "Failed to parse certificate: #{reason}"
            )
        end
      end
    end

    update :update do
      primary? true
      accept [:name]
      # Only name can be updated, all other fields are immutable
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change fn changeset, _context ->
        file_path = changeset.data.certificate_file_path

        Ash.Changeset.before_action(changeset, fn changeset ->
          # Delete file from filesystem (idempotent - don't fail if already deleted)
          if File.exists?(file_path) do
            case File.rm(file_path) do
              :ok ->
                :ok

              {:error, reason} ->
                Logger.warning(
                  "Failed to delete CA certificate file #{file_path}: #{inspect(reason)}"
                )
            end
          end

          changeset
        end)
        |> Ash.Changeset.after_action(fn _changeset, result ->
          # Broadcast SSL settings update
          tenant_id = result.tenant_id

          Phoenix.PubSub.broadcast(
            PubSub,
            "tenant:#{tenant_id}",
            {:ssl_settings_updated, tenant_id}
          )

          Logger.info("CA certificate destroyed for tenant #{tenant_id}: #{result.name}")

          {:ok, result}
        end)
      end
    end

    read :for_tenant do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        Ash.Query.sort(query, inserted_at: :desc)
      end
    end

    read :expiring_soon do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :days_threshold, :integer do
        allow_nil? true
        default 30
      end

      prepare fn query, _context ->
        tenant_id = Ash.Query.get_argument(query, :tenant_id)
        days_threshold = Ash.Query.get_argument(query, :days_threshold)

        # Calculate the threshold datetime
        threshold_datetime = DateTime.add(DateTime.utc_now(), days_threshold, :day)

        query
        |> Ash.Query.filter(expr(tenant_id == ^tenant_id and valid_until <= ^threshold_datetime))
        |> Ash.Query.sort(valid_until: :asc)
      end
    end
  end

  policies do
    # Allow system operations (background jobs, internal services)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read certificates in their tenant
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    # Tenant admins can manage certificates
    policy action_type([:create, :update, :destroy]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:owner, :admin]
                     )
                   )
    end
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/reactive_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      description "Friendly name for this CA certificate"
      allow_nil? false
      constraints max_length: 255
    end

    attribute :certificate_file_path, :string do
      description "Filesystem path to PEM file"
      allow_nil? false
      public? true
    end

    # Parsed certificate metadata
    attribute :subject, :string do
      description "Certificate subject DN"
      allow_nil? false
    end

    attribute :issuer, :string do
      description "Certificate issuer DN"
      allow_nil? false
    end

    attribute :valid_from, :utc_datetime do
      description "Certificate validity start date"
      allow_nil? false
    end

    attribute :valid_until, :utc_datetime do
      description "Certificate validity end date"
      allow_nil? false
    end

    attribute :fingerprint_sha256, :string do
      description "SHA-256 fingerprint of the certificate"
      allow_nil? false
    end

    attribute :serial_number, :string do
      description "Certificate serial number"
      allow_nil? false
    end

    attribute :key_type, :string do
      description "Public key type (RSA, ECDSA, etc.)"
      allow_nil? false
    end

    attribute :key_size, :integer do
      description "Key size in bits"
      allow_nil? false
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
    end
  end

  calculations do
    calculate :is_expired, :boolean, expr(valid_until < now()) do
      description "Whether the certificate has expired"
    end

    calculate :days_until_expiry,
              :integer,
              expr(fragment("EXTRACT(DAY FROM (? - ?))", valid_until, now())) do
      description "Number of days until certificate expires (negative if expired)"
    end

    calculate :expiry_status, :atom do
      description "Expiry status: :valid, :expiring_soon, or :expired"

      calculation fn records, _context ->
        Enum.map(records, fn record ->
          now = DateTime.utc_now()
          days_until = DateTime.diff(record.valid_until, now, :day)

          status =
            cond do
              days_until < 0 -> :expired
              days_until < 30 -> :expiring_soon
              true -> :valid
            end

          {record, status}
        end)
      end
    end
  end

  identities do
    identity :unique_fingerprint_per_tenant, [:tenant_id, :fingerprint_sha256]
  end

  # Helper functions

  defp build_certificate_path(tenant_id, cert_id) do
    base_dir =
      Application.get_env(:reactive_proxy, :storage_paths)[:ca_cert_base_dir] || "priv/ssl"

    Path.join([base_dir, "tenants", tenant_id, "ca_certs", "#{cert_id}.pem"])
  end

  defp broadcast_ssl_update(changeset) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    Ash.Changeset.after_action(changeset, fn _changeset, result ->
      Phoenix.PubSub.broadcast(
        PubSub,
        "tenant:#{tenant_id}",
        {:ssl_settings_updated, tenant_id}
      )

      Logger.info("CA certificate created for tenant #{tenant_id}: #{result.name}")

      {:ok, result}
    end)
  end
end
