defmodule ReactiveProxy.Proxy.CertificateError do
  @moduledoc """
  Record certificate verification failures for visibility and remediation.

  Certificate errors are created automatically when SSL/TLS verification fails
  during upstream HTTPS requests. They provide visibility in the Monitor UI
  and guidance for remediation.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer

  require Logger

  postgres do
    table "certificate_errors"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :http_exchange, on_delete: :nilify
    end
  end

  code_interface do
    define :create
    define :read
    define :destroy
    define :for_tenant, args: [:tenant_id]
    define :for_host, args: [:tenant_id, :host]
    define :recent_errors, args: [:tenant_id, {:optional, :hours}]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :http_exchange_id,
        :host,
        :port,
        :error_type,
        :error_message,
        :server_certificate_pem,
        :server_certificate_chain,
        :occurred_at
      ]
    end

    read :for_tenant do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        Ash.Query.sort(query, occurred_at: :desc)
      end
    end

    read :for_host do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :host, :string do
        allow_nil? false
      end

      prepare fn query, _context ->
        tenant_id = Ash.Query.get_argument(query, :tenant_id)
        host = Ash.Query.get_argument(query, :host)

        query
        |> Ash.Query.filter(expr(tenant_id == ^tenant_id and host == ^host))
        |> Ash.Query.sort(occurred_at: :desc)
      end
    end

    read :recent_errors do
      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :hours, :integer do
        allow_nil? true
        default 24
      end

      prepare fn query, _context ->
        tenant_id = Ash.Query.get_argument(query, :tenant_id)
        hours = Ash.Query.get_argument(query, :hours)

        # Calculate threshold datetime
        threshold_datetime = DateTime.add(DateTime.utc_now(), -hours, :hour)

        query
        |> Ash.Query.filter(expr(tenant_id == ^tenant_id and occurred_at >= ^threshold_datetime))
        |> Ash.Query.sort(occurred_at: :desc)
      end
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :host, :string do
      description "Hostname where error occurred"
      allow_nil? false
      constraints max_length: 255
    end

    attribute :port, :integer do
      description "Port where error occurred"
      allow_nil? false
      constraints min: 1, max: 65535
    end

    attribute :error_type, :atom do
      description "Type of certificate error"
      allow_nil? false

      constraints one_of: [
                    :unknown_ca,
                    :hostname_mismatch,
                    :expired,
                    :not_yet_valid,
                    :self_signed,
                    :chain_invalid,
                    :revoked,
                    :unknown
                  ]
    end

    attribute :error_message, :string do
      description "Human-readable error message"
      allow_nil? false
      constraints max_length: 1000
    end

    attribute :server_certificate_pem, :string do
      description "PEM-encoded server certificate (if available)"
      allow_nil? true
    end

    attribute :server_certificate_chain, {:array, :string} do
      description "PEM-encoded certificate chain (if available)"
      allow_nil? false
      default []
    end

    attribute :occurred_at, :utc_datetime do
      description "When the error occurred"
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

    belongs_to :http_exchange, ReactiveProxy.Proxy.HttpExchange do
      allow_nil? true
      attribute_writable? true
    end
  end

  calculations do
    calculate :remediation_suggestion, :string do
      description "Suggested remediation action based on error type"

      calculation fn records, _context ->
        Enum.map(records, fn record ->
          suggestion =
            case record.error_type do
              :unknown_ca ->
                "Add the server's CA certificate to your trust store, or add #{record.host} to the verification skip list"

              :hostname_mismatch ->
                "Verify DNS configuration for #{record.host}, or add to skip list if intentional"

              :expired ->
                "Contact the server administrator to renew the certificate, or add #{record.host} to skip list temporarily"

              :not_yet_valid ->
                "Check system clock, or add #{record.host} to skip list if certificate is pre-issued"

              :self_signed ->
                "Add the self-signed certificate to your trust store, or add #{record.host} to skip list"

              :chain_invalid ->
                "Add missing intermediate CA certificates to your trust store"

              :revoked ->
                "This is a security issue. Contact the server administrator. Do NOT add to skip list."

              :unknown ->
                "Review error details and contact support if issue persists"
            end

          {record, suggestion}
        end)
      end
    end

    calculate :can_skip_verification, :boolean, expr(error_type != :revoked) do
      description "Whether this error type allows adding host to skip list"
    end
  end
end
