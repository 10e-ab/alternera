defmodule App10eProxy.Proxy.ProxyRequest do
  @moduledoc """
  Represents an HTTP request that passed through the proxy.
  """

  use Ash.Resource,
    domain: App10eProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_requests"
    repo App10eProxy.Repo
  end

  code_interface do
    domain App10eProxy.Proxy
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
        :body,
        :client_ip,
        :user_agent,
        :requested_at
      ]
    end

    update :update do
      primary? true
      accept [:headers, :body]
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

    attribute :body, :string do
      description "Request body content"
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

    create_timestamp :created_at
    update_timestamp :updated_at
  end

  relationships do
    has_one :response, App10eProxy.Proxy.ProxyResponse do
      destination_attribute :request_id
    end
  end
end
