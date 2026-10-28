defmodule AlterneraProxy.Proxy.CertificateError do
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
    domain: AlterneraProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    primary_read_warning?: false,
    extensions: [AshJsonApi.Resource]

  postgres do
    table "certificate_errors"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :http_exchange, on_delete: :nilify
    end
  end

  @doc """
  Maps Erlang SSL handshake error reasons to our error_type atoms and human-readable messages.

  Returns a tuple of `{error_type, error_message}`.

  ## Examples

      iex> AlterneraProxy.Proxy.CertificateError.classify_ssl_error({:tls_alert, {:unknown_ca, _}})
      {:alert_unknown_ca, "Client does not trust the proxy's CA certificate"}

      iex> AlterneraProxy.Proxy.CertificateError.classify_ssl_error(:timeout)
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

  # The two ways a client that does not trust the tenant CA shows up when it
  # does not send `unknown_ca`. Both are attributed to `:alert_unknown_ca`
  # because the leaf the client just rejected was minted for the very host it
  # asked for and is never expired, so distrust of the issuing CA is what is
  # left. The message says the type is inferred.
  #
  # Java (JSSE) sends `certificate_unknown` for an untrusted issuer. Only an
  # alert the client sent counts: OTP's text reads "received CLIENT ALERT"
  # for those, and the MITM handshake never requests a client certificate, so
  # the proxy has no reason to raise one of its own.
  defp do_classify_ssl_error({:tls_alert, {:certificate_unknown, text}} = reason) do
    if alert_text_contains?(text, "received CLIENT ALERT") do
      {:alert_unknown_ca,
       "Client rejected the proxy's certificate (certificate_unknown); " <>
         "this almost always means it does not trust the proxy's CA certificate"}
    else
      classify_unrecognised_alert(reason)
    end
  end

  # TLS 1.3 clients such as curl/OpenSSL send their rejection as a plaintext
  # alert record (content type 21) after the server's encrypted flight, while
  # OTP in `wait_finished` accepts only encrypted records. OTP then raises
  # `bad_record_mac` itself with `{record_type_mismatch,21}` and never reads
  # the alert. The same client over TLS 1.2 reports a clean `unknown_ca`.
  # A `bad_record_mac` without both markers is a genuine record failure and
  # stays unknown.
  defp do_classify_ssl_error({:tls_alert, {:bad_record_mac, text}} = reason) do
    if alert_text_contains?(text, "wait_finished") and
         alert_text_contains?(text, "record_type_mismatch,21") do
      {:alert_unknown_ca,
       "Client aborted the TLS 1.3 handshake after receiving the proxy's certificate; " <>
         "its alert could not be read (bad_record_mac). " <>
         "Most often the client does not trust the proxy's CA certificate"}
    else
      classify_unrecognised_alert(reason)
    end
  end

  defp do_classify_ssl_error({:tls_alert, alert_tuple} = reason) when is_tuple(alert_tuple),
    do: classify_unrecognised_alert(reason)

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

  # OTP's alert text names the side that raised the alert: "received CLIENT
  # ALERT" for one the client sent, "generated SERVER ALERT" for one the
  # proxy raised. Saying "received" for both blamed the client for alerts
  # such as a locally generated `bad_record_mac`.
  defp classify_unrecognised_alert({:tls_alert, alert_tuple}) do
    description = inspect(elem(alert_tuple, 0))
    text = if tuple_size(alert_tuple) > 1, do: elem(alert_tuple, 1)

    cond do
      alert_text_contains?(text, "received CLIENT ALERT") ->
        {:unknown, "TLS alert received from the client: #{description}"}

      alert_text_contains?(text, "generated SERVER ALERT") ->
        {:unknown, "TLS alert raised by the proxy: #{description}"}

      true ->
        {:unknown, "TLS alert: #{description}"}
    end
  end

  # OTP's text is a flat charlist, but this runs on the connection process:
  # a list that is not valid chardata must not crash it, only fail to match.
  defp alert_text_contains?(text, fragment) when is_list(text) do
    text |> List.to_string() |> alert_text_contains?(fragment)
  rescue
    _ in [ArgumentError, UnicodeConversionError] -> false
  end

  defp alert_text_contains?(text, fragment) when is_binary(text),
    do: String.contains?(text, fragment)

  defp alert_text_contains?(_text, _fragment), do: false

  json_api do
    derive_filter? false
    derive_sort? false
    type "certificate_error"

    routes do
      base "/tenants/:tenant_id/certificate-errors"
      # `derive_sort? false` above does not reach the route: ash_json_api reads
      # the resource option under the key `:derive_sort`, so it is set here too.
      index :api_read, derive_sort?: false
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
    define :destroy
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

      prepare AlterneraProxy.Proxy.Preparations.LimitDefaultDateRange
    end

    read :api_read do
      pagination offset?: true, default_limit: 100, max_page_size: 1000
      prepare AlterneraProxy.Proxy.Preparations.LimitDefaultDateRange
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
  end

  policies do
    # Allow system operations (proxy server, background jobs)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Tenant members can read and delete certificate errors in their tenant
    policy action_type([:read, :destroy]) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Only system can create certificate errors (via proxy server)
    policy action_type(:create) do
      forbid_if always()
    end
  end

  preparations do
    # Partitioned traffic table: every read must be able to prune partitions.
    # See AlterneraProxy.Proxy.Errors.TimeRangeRequired.
    prepare AlterneraProxy.Proxy.Preparations.RequireTimeRange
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
      default &AlterneraProxy.InstanceIdentity.id/0
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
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

    belongs_to :http_exchange, AlterneraProxy.Proxy.HttpExchange do
      allow_nil? true
      attribute_writable? true
    end

    belongs_to :inbound_connection, AlterneraProxy.Proxy.InboundConnection do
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
