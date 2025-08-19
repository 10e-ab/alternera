defmodule AliveProxy.Proxy.ProxyResponse do
  @moduledoc """
  Represents an HTTP response from the upstream server through the proxy.
  """

  use Ash.Resource,
    domain: AliveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_responses"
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
        :request_id,
        :status_code,
        :headers,
        :text_body,
        :binary_body,
        :body_file_path,
        :content_type,
        :body_size,
        :storage_type,
        :is_truncated,
        :response_time_ms,
        :retry_count,
        :responded_at,
        :user_id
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
        :is_truncated,
        :response_time_ms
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

    attribute :status_code, :integer do
      allow_nil? false

      description "HTTP status code (200, 404, etc.) or 0 for connection failures where no HTTP response was sent"
    end

    attribute :headers, :map do
      description "HTTP response headers as key-value pairs"
      default %{}
    end

    attribute :text_body, :string do
      description "Text-based response body content (for small text bodies)"
    end

    attribute :binary_body, :binary do
      description "Binary response body content (for small binary bodies)"
    end

    attribute :body_file_path, :string do
      description "Path to disk file containing large body content"
    end

    attribute :content_type, :string do
      description "Content-Type of the response body"
    end

    attribute :body_size, :integer do
      description "Original size of the response body in bytes"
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

    attribute :response_time_ms, :integer do
      description "Time taken to receive response in milliseconds"
    end

    attribute :retry_count, :integer do
      description "Number of retries attempted before getting the response"
      default 0
    end

    attribute :responded_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      description "Timestamp when the response was received"
    end

    create_timestamp :created_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :request, AliveProxy.Proxy.ProxyRequest do
      primary_key? false
      allow_nil? false
    end
    
    belongs_to :user, AliveProxy.Accounts.User do
      allow_nil? true
      description "The user who made the request through the proxy"
    end
  end
end
