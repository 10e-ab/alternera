defmodule AliveProxy.Proxy.ProxyRequest do
  @moduledoc """
  Represents an HTTP request that passed through the proxy.
  """

  use Ash.Resource,
    domain: AliveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_requests"
    repo AliveProxy.Repo
  end

  code_interface do
    domain AliveProxy.Proxy
    define :create
    define :read
    define :update
  end

  actions do
    defaults [:read]

    create :create do
      primary? true

      accept [
        :method,
        :url,
        :headers,
        :query_params,
        :text_body,
        :binary_body,
        :body_file_path,
        :content_type,
        :body_size,
        :storage_type,
        :is_truncated,
        :client_ip,
        :user_agent,
        :requested_at,
        :user_id,
        :auth_method,
        :auth_ip
      ]
    end

    update :update do
      primary? true

      accept [
        :headers,
        :text_body,
        :binary_body,
        :body_file_path,
        :content_type,
        :body_size,
        :storage_type,
        :is_truncated
      ]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    policy always() do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :method, :string do
      allow_nil? false
      description "HTTP method (GET, POST, etc.)"
    end

    attribute :url, :string do
      allow_nil? false
      description "Full URL of the request"
    end

    attribute :headers, :map do
      description "HTTP headers as key-value pairs"
      default %{}
    end

    attribute :query_params, :map do
      description "URL query parameters as key-value pairs"
      default %{}
    end

    attribute :text_body, :string do
      description "Text-based request body content (for small text bodies)"
    end

    attribute :binary_body, :binary do
      description "Binary request body content (for small binary bodies)"
    end

    attribute :body_file_path, :string do
      description "Path to disk file containing large body content"
    end

    attribute :content_type, :string do
      description "Content-Type of the request body"
    end

    attribute :body_size, :integer do
      description "Original size of the request body in bytes"
      default 0
    end

    attribute :storage_type, :atom do
      description "How the body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :is_truncated, :boolean do
      description "Whether the body was truncated due to size limits"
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

    create_timestamp :created_at
    update_timestamp :updated_at
  end

  relationships do
    has_one :response, AliveProxy.Proxy.ProxyResponse do
      destination_attribute :request_id
      sort created_at: :desc
    end
    
    belongs_to :user, AliveProxy.Accounts.User do
      allow_nil? true
      description "The user who made the request through the proxy"
    end
  end
end
