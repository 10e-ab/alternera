defmodule ReactiveProxy.Proxy.CertificateError do
  @moduledoc """
  Record certificate verification failures for visibility and remediation.

  Certificate errors are created automatically when SSL/TLS verification fails
  in two scenarios:

  1. **Upstream verification** (`:upstream` direction): When the proxy cannot verify
     an upstream server's certificate during outbound HTTPS requests.

  2. **Client handshake** (`:client_handshake` direction): When a client cannot
     establish an SSL/TLS connection with the proxy during MITM interception.

  Both scenarios provide visibility in the Monitor UI and guidance for remediation.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  alias ReactiveProxy.Partition.UUIDv7

  postgres do
    table "certificate_errors"
    repo ReactiveProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :http_exchange, on_delete: :nilify
    end
  end

  @doc """
  Maps Erlang SSL handshake error reasons to our error_type atoms and human-readable messages.

  Returns a tuple of `{error_type, error_message}`.

  ## Examples

      iex> ReactiveProxy.Proxy.CertificateError.classify_ssl_error({:tls_alert, {:unknown_ca, _}})
      {:alert_unknown_ca, "Client does not trust the proxy's CA certificate"}

      iex> ReactiveProxy.Proxy.CertificateError.classify_ssl_error(:timeout)
      {:handshake_timeout, "SSL handshake timed out"}
  """
  def classify_ssl_error(error_reason), do: do_classify_ssl_error(error_reason)

  # TLS Alert errors (from client)
  defp do_classify_ssl_error({:tls_alert, {:unknown_ca, _}}),
    do: {:alert_unknown_ca, "Client does not trust the proxy's CA certificate"}

  defp do_classify_ssl_error({:tls_alert, {:bad_certificate, _}}),
    do: {:alert_bad_certificate, "Client rejected the proxy's certificate"}

  defp do_classify_ssl_error({:tls_alert, {:certificate_expired, _}}),
    do: {:alert_certificate_expired, "The proxy's certificate has expired"}

  defp do_classify_ssl_error({:tls_alert, {:protocol_version, _}}),
    do: {:protocol_version, "SSL/TLS protocol version mismatch"}

  defp do_classify_ssl_error({:tls_alert, {:handshake_failure, _}}),
    do: {:cipher_mismatch, "SSL handshake failure - possibly cipher mismatch"}

  defp do_classify_ssl_error({:tls_alert, {:insufficient_security, _}}),
    do: {:cipher_mismatch, "Client requires stronger security than proxy offers"}

  defp do_classify_ssl_error({:tls_alert, alert_tuple}) when is_tuple(alert_tuple),
    do: {:unknown, "TLS alert received: #{inspect(elem(alert_tuple, 0))}"}

  # Timeout errors
  defp do_classify_ssl_error(:timeout), do: {:handshake_timeout, "SSL handshake timed out"}
  defp do_classify_ssl_error({:timeout, _}), do: {:handshake_timeout, "SSL handshake timed out"}

  # Protocol errors
  defp do_classify_ssl_error(:protocol_version),
    do: {:protocol_version, "SSL/TLS protocol version not supported"}

  defp do_classify_ssl_error({:protocol_version, _}),
    do: {:protocol_version, "SSL/TLS protocol version mismatch"}

  # Connection errors
  defp do_classify_ssl_error(:closed), do: {:unknown, "Connection closed during SSL handshake"}

  defp do_classify_ssl_error({:error, :closed}),
    do: {:unknown, "Connection closed during SSL handshake"}

  defp do_classify_ssl_error(:econnreset), do: {:unknown, "Connection reset during SSL handshake"}

  defp do_classify_ssl_error(:econnrefused),
    do: {:unknown, "Connection refused during SSL handshake"}

  # Generic catch-all
  defp do_classify_ssl_error(error), do: {:unknown, "SSL handshake failed: #{inspect(error)}"}

  json_api do
    derive_filter? false
    derive_sort? false
    type "certificate_error"

    routes do
      base "/tenants/:tenant_id/certificate-errors"
      index :api_read
      get :read
    end

    default_fields [
      :id,
      :host,
      :port,
      :error_direction,
      :error_type,
      :error_message,
      :occurred_at,
      :inserted_at
    ]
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
    defaults [:destroy]

    read :read do
      primary? true

      pagination offset?: true,
                 keyset?: true,
                 required?: false,
                 default_limit: 100,
                 max_page_size: 250

      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :http_exchange_id,
        :inbound_connection_id,
        :host,
        :port,
        :error_direction,
        :error_type,
        :error_message,
        :server_certificate_pem,
        :server_certificate_chain,
        :occurred_at
      ]
    end

    read :for_tenant do
      # Same 24h default + scan cap the primary read carries: this action is
      # exposed to the monitor and JSON:API, and `certificate_errors` is
      # partitioned. Callers wanting older rows pass date arguments.
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange

      argument :tenant_id, :uuid do
        allow_nil? false
      end

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        Ash.Query.sort(query, id: :desc)
      end
    end

    read :for_host do
      # Same 24h default + scan cap the primary read carries: this action is
      # exposed to the monitor and JSON:API, and `certificate_errors` is
      # partitioned. Callers wanting older rows pass date arguments.
      prepare ReactiveProxy.Proxy.Preparations.LimitDefaultDateRange

      argument :tenant_id, :uuid do
        allow_nil? false
      end

      argument :host, :string do
        allow_nil? false
      end

      filter expr(tenant_id == ^arg(:tenant_id) and host == ^arg(:host))

      prepare fn query, _context ->
        Ash.Query.sort(query, id: :desc)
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

      filter expr(tenant_id == ^arg(:tenant_id))

      prepare fn query, _context ->
        hours = Ash.Query.get_argument(query, :hours)
        cutoff = DateTime.add(DateTime.utc_now(), -hours, :hour)
        cutoff_id = UUIDv7.from_datetime(cutoff)

        query
        |> Ash.Query.do_filter(id: [greater_than_or_equal: cutoff_id])
        |> Ash.Query.sort(id: :desc)
      end
    end
  end

  policies do
    # Allow system operations (proxy server, background jobs)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read and delete certificate errors in their tenant
    policy action_type([:read, :destroy]) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    # Only system can create certificate errors (via proxy server)
    policy action_type(:create) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See ReactiveProxy.Proxy.Errors.TimeRangeRequired.
    prepare ReactiveProxy.Proxy.Preparations.RequireTimeRange
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :host, :string do
      description "Hostname where error occurred"
      allow_nil? false
      constraints max_length: 255
    end

    attribute :port, :integer do
      description "Port where error occurred"
      allow_nil? false
      constraints min: 1, max: 65_535
    end

    attribute :error_direction, :atom do
      description "Direction of SSL error: :upstream (proxy verifying backend) or :client_handshake (client connecting to proxy)"
      allow_nil? false
      default :upstream
      constraints one_of: [:upstream, :client_handshake]
    end

    attribute :error_type, :atom do
      description "Type of certificate error"
      allow_nil? false

      constraints one_of: [
                    # Upstream verification errors
                    :unknown_ca,
                    :hostname_mismatch,
                    :expired,
                    :not_yet_valid,
                    :self_signed,
                    :chain_invalid,
                    :revoked,
                    # Client handshake errors
                    :handshake_timeout,
                    :protocol_version,
                    :cipher_mismatch,
                    :alert_unknown_ca,
                    :alert_bad_certificate,
                    :alert_certificate_expired,
                    # Client certificate refused BY the proxy at the secure
                    # ingress TLS endpoint (feature 029). Unlike the `alert_*`
                    # values — which are the client rejecting us — this is our
                    # own refusal of an unknown/inactive/expired registration.
                    :proxy_client_cert_rejected,
                    # Generic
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

    attribute :instance_id, :string do
      description "Stable identity of the proxy instance that recorded this error (InstanceIdentity.id/0). Pure attribution — unlike the connection resources this is never used for sweep scoping. Needed because `inbound_connection_id` is nil on the paths that fail before a connection row exists (e.g. a client-certificate refusal at the TLS endpoint), so the instance is not otherwise derivable. Nil for rows written before this was stamped."
      default &ReactiveProxy.InstanceIdentity.id/0
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      # Public so the nested JSON:API `get` route
      # `/tenants/:tenant_id/certificate-errors/:id` can scope the lookup on the
      # `:tenant_id` path param — AshJsonApi builds that filter from the public
      # field set, and a private `tenant_id` makes it raise
      # `Ash.Error.Query.NoSuchField`, which surfaces as a bare 400. Not in
      # `default_fields`, so it stays out of responses. Same reason as
      # `TenantCertificate.tenant_id`; index routes never needed it.
      public? true
    end

    belongs_to :http_exchange, ReactiveProxy.Proxy.HttpExchange do
      allow_nil? true
      attribute_writable? true
    end

    belongs_to :inbound_connection, ReactiveProxy.Proxy.InboundConnection do
      allow_nil? true
      attribute_writable? true
    end
  end

  calculations do
    calculate :remediation_suggestion, :string do
      description "Suggested remediation action based on error type and direction"

      calculation fn records, _context ->
        Enum.map(records, fn record ->
          case {record.error_direction, record.error_type} do
            # Upstream errors
            {:upstream, :unknown_ca} ->
              "Add the server's CA certificate to your trust store, or add #{record.host} to the verification skip list"

            {:upstream, :hostname_mismatch} ->
              "Verify DNS configuration for #{record.host}, or add to skip list if intentional"

            {:upstream, :expired} ->
              "Contact the server administrator to renew the certificate, or add #{record.host} to skip list temporarily"

            {:upstream, :not_yet_valid} ->
              "Check system clock, or add #{record.host} to skip list if certificate is pre-issued"

            {:upstream, :self_signed} ->
              "Add the self-signed certificate to your trust store, or add #{record.host} to skip list"

            {:upstream, :chain_invalid} ->
              "Add missing intermediate CA certificates to your trust store"

            {:upstream, :revoked} ->
              "This is a security issue. Contact the server administrator. Do NOT add to skip list."

            # Client handshake errors
            {:client_handshake, :alert_unknown_ca} ->
              "Install the proxy's CA certificate on client devices attempting to connect to #{record.host}"

            {:client_handshake, :alert_bad_certificate} ->
              "Verify the proxy's certificate configuration and ensure it's properly generated for #{record.host}"

            {:client_handshake, :alert_certificate_expired} ->
              "Renew the proxy's certificate - it has expired and clients cannot connect to #{record.host}"

            {:client_handshake, :handshake_timeout} ->
              "Check network connectivity and client SSL/TLS configuration when connecting to #{record.host}"

            {:client_handshake, :protocol_version} ->
              "Update client SSL/TLS version support or adjust proxy TLS version settings for #{record.host}"

            {:client_handshake, :cipher_mismatch} ->
              "Update client cipher suite support or adjust proxy SSL cipher configuration for #{record.host}"

            # An unregistered certificate never reaches this table: the
            # recorder resolves the tenant from the same store the handshake
            # matched against, so an unknown fingerprint is logged and
            # dropped. Every row here therefore HAS a registration, and the
            # error message already names which of its checks failed.
            {:client_handshake, :proxy_client_cert_rejected} ->
              "The certificate presented from #{record.host} is registered but failed a check - the error message names which one. Review its registration and the proxy user it is assigned to."

            {_, :unknown} ->
              "Review error details and contact support if issue persists"

            _ ->
              "Review error details for #{record.host}"
          end
        end)
      end
    end

    calculate :can_skip_verification,
              :boolean,
              expr(error_type != :revoked and error_direction == :upstream) do
      description "Whether this error type allows adding host to skip list (upstream errors only)"
    end
  end
end
