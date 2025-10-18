defmodule ReactiveProxy.Proxy.HttpExchange do
  @moduledoc """
  Represents a complete HTTP exchange (request and response) that passed through the proxy.
  Combines the data from both proxy_requests and proxy_responses tables into a single record.
  This resource is immutable - exchanges cannot be updated after creation.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "http_exchanges"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        # Request fields
        :method,
        :url,
        :request_headers,
        :query_params,
        :request_text_body,
        :request_binary_body,
        :request_body_file_path,
        :request_content_type,
        :request_body_size,
        :request_storage_type,
        :request_is_truncated,
        :request_body_decompressed,
        :client_ip,
        :user_agent,
        :requested_at,
        :auth_method,
        :auth_ip,
        # Response fields
        :status_code,
        :response_headers,
        :response_text_body,
        :response_binary_body,
        :response_body_file_path,
        :response_content_type,
        :response_body_size,
        :response_storage_type,
        :response_is_truncated,
        :response_body_decompressed,
        :response_time_ms,
        :retry_count,
        :responded_at,
        # Routing rules tracking
        :rules_applied,
        :applied_rule_ids,
        :compiled_rules_version,
        :rule_evaluation_time_us,
        :rule_evaluation_mode,
        # Multitenancy fields
        :tenant_id,
        :proxy_user_id,
        # Protocol fields
        :client_protocol,
        :protocol_version,
        :protocol_negotiated,
        :alpn_protocol,
        :http2_stream_id,
        :http2_multiplexed,
        # Legacy field (will be migrated)
        :user_id
      ]
    end

    # No update action - exchanges are immutable
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can do everything
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # Users with any role in the tenant can read exchanges
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end

    # Only system can create exchanges (from proxy server)
    policy action_type(:create) do
      authorize_if always()
    end

    # Tenant admins and owners can delete exchanges (including bulk delete)
    policy action_type(:destroy) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:admin, :owner]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    # Request attributes
    attribute :method, :string do
      allow_nil? false
      description "HTTP method (GET, POST, etc.)"
    end

    attribute :url, :string do
      allow_nil? false
      description "Full URL of the request"
    end

    attribute :request_headers, :map do
      description "HTTP request headers as key-value pairs"
      default %{}
    end

    attribute :query_params, :map do
      description "URL query parameters as key-value pairs"
      default %{}
    end

    attribute :request_text_body, :string do
      description "Text-based request body content (for small text bodies)"
    end

    attribute :request_binary_body, :binary do
      description "Binary request body content (for small binary bodies)"
    end

    attribute :request_body_file_path, :string do
      description "Path to disk file containing large request body content"
    end

    attribute :request_content_type, :string do
      description "Content-Type of the request body"
    end

    attribute :request_body_size, :integer do
      description "Original size of the request body in bytes"
      default 0
    end

    attribute :request_storage_type, :atom do
      description "How the request body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :request_is_truncated, :boolean do
      description "Whether the request body was truncated due to size limits"
      default false
    end

    attribute :request_body_decompressed, :boolean do
      description "Whether the request body was decompressed before storage"
      default false
    end

    attribute :client_ip, :string do
      description "IP address of the client making the request"
    end

    attribute :user_agent, :string do
      description "User-Agent header value"
    end

    attribute :requested_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      description "Timestamp when the request was made"
    end

    attribute :auth_method, :string do
      allow_nil? true
      description "Authentication method used (ip, basic, both)"
    end

    attribute :auth_ip, :string do
      allow_nil? true
      description "IP address used for authentication if IP auth was used"
    end

    # Client protocol attribute (browser/client to proxy)
    attribute :client_protocol, :string do
      default "HTTP/1.1"
      description "Protocol used by the client to connect to the proxy (HTTP/1.1 or HTTP/2)"
    end

    # Protocol attributes (proxy to upstream)
    attribute :protocol_version, :string do
      default "HTTP/1.1"
      description "HTTP protocol version used for the request/response"
    end

    attribute :protocol_negotiated, :boolean do
      default false
      description "Whether the protocol was negotiated (e.g., via ALPN)"
    end

    attribute :alpn_protocol, :string do
      allow_nil? true
      description "The ALPN negotiated protocol (e.g., 'h2', 'http/1.1')"
    end

    attribute :http2_stream_id, :integer do
      allow_nil? true
      description "HTTP/2 stream identifier for multiplexed connections"
    end

    attribute :http2_multiplexed, :boolean do
      default false
      description "Whether HTTP/2 multiplexing was used for this exchange"
    end

    # Response attributes
    attribute :status_code, :integer do
      allow_nil? true
      description "HTTP status code (200, 404, etc.) or 0 for connection failures"
    end

    attribute :response_headers, :map do
      description "HTTP response headers as key-value pairs"
      default %{}
    end

    attribute :response_text_body, :string do
      description "Text-based response body content (for small text bodies)"
    end

    attribute :response_binary_body, :binary do
      description "Binary response body content (for small binary bodies)"
    end

    attribute :response_body_file_path, :string do
      description "Path to disk file containing large response body content"
    end

    attribute :response_content_type, :string do
      description "Content-Type of the response body"
    end

    attribute :response_body_size, :integer do
      description "Original size of the response body in bytes"
      default 0
    end

    attribute :response_storage_type, :atom do
      description "How the response body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :response_is_truncated, :boolean do
      description "Whether the response body was truncated due to size limits"
      default false
    end

    attribute :response_body_decompressed, :boolean do
      description "Whether the response body was decompressed before storage"
      default false
    end

    attribute :response_time_ms, :integer do
      description "Time taken to receive response in milliseconds"
    end

    attribute :retry_count, :integer do
      description "Number of retries attempted before getting the response"
      default 0
    end

    attribute :responded_at, :utc_datetime_usec do
      allow_nil? true
      description "Timestamp when the response was received"
    end

    # Routing rules tracking
    attribute :rules_applied, :boolean do
      default false
      description "Whether any routing rules were applied to this exchange"
    end

    attribute :applied_rule_ids, {:array, :uuid} do
      default []
      description "IDs of routing rules that were applied to this exchange"
    end

    attribute :compiled_rules_version, :integer do
      allow_nil? true
      description "Version of compiled rules used for evaluation (if compiled mode was used)"
    end

    attribute :rule_evaluation_time_us, :integer do
      allow_nil? true
      description "Time taken to evaluate routing rules in microseconds"
    end

    attribute :rule_evaluation_mode, :atom do
      allow_nil? true
      constraints one_of: [:compiled, :interpreted]
      description "Whether rules were evaluated in compiled or interpreted mode"
    end

    create_timestamp :created_at
    # No update_timestamp since this resource is immutable
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      description "The tenant this exchange belongs to"
    end

    belongs_to :proxy_user, ReactiveProxy.Accounts.ProxyUser do
      allow_nil? true
      description "The proxy user who made the request"
    end

    # Legacy relationship - will be removed after migration
    belongs_to :user, ReactiveProxy.Accounts.User do
      allow_nil? true
      description "The user who made the request through the proxy (legacy)"
    end
  end
end
