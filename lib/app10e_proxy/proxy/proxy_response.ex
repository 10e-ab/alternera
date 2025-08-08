defmodule App10eProxy.Proxy.ProxyResponse do
  @moduledoc """
  Represents an HTTP response from the upstream server through the proxy.
  """

  use Ash.Resource,
    domain: App10eProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "proxy_responses"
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
        :request_id,
        :status_code,
        :headers,
        :body,
        :response_time_ms,
        :retry_count,
        :responded_at
      ]
    end

    update :update do
      primary? true
      accept [:headers, :body, :response_time_ms]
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
      description "HTTP status code (200, 404, etc.)"
    end

    attribute :headers, :map do
      description "HTTP response headers as key-value pairs"
      default %{}
    end

    attribute :body, :string do
      description "Response body content"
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
    belongs_to :request, App10eProxy.Proxy.ProxyRequest do
      primary_key? false
      allow_nil? false
    end
  end
end
