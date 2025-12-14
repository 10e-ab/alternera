defmodule ReactiveProxy.Testing.Test do
  @moduledoc """
  Test resource for creating mocks and assertions for testing purposes.

  Supports both mock-style tests (return specific responses) and assertion-style tests
  (verify certain conditions are met). Can be created from existing requests or as
  standalone tests with custom conditions.
  """

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "tests"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "test"

    routes do
      base "/tenants/:tenant_id/tests"
      get :read
      post :create
      patch :update
      delete :destroy
      index :by_tenant
    end
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :update
    define :destroy
    define :list_by_priority
    define :list_enabled
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :type,
        :enabled,
        :priority,
        :conditions,
        :assertions,
        :response_delay_ms,
        :request_headers,
        :query_params,
        :request_text_body,
        :request_binary_body,
        :request_body_file_path,
        :request_content_type,
        :request_body_size,
        :request_storage_type,
        :request_is_truncated,
        :status_code,
        :response_headers,
        :response_text_body,
        :response_binary_body,
        :response_body_file_path,
        :response_content_type,
        :response_body_size,
        :response_storage_type,
        :response_is_truncated,
        :response_time_ms,
        :client_ip,
        :user_agent,
        :created_from_request_id,
        :last_staleness_check_at,
        :update_available,
        :last_updated_from_exchange_id,
        :similarity_config,
        :url_pattern_config,
        :ignored_diff_patterns
      ]
    end

    update :update do
      primary? true

      accept [
        :name,
        :description,
        :type,
        :enabled,
        :priority,
        :conditions,
        :assertions,
        :response_delay_ms,
        :request_headers,
        :query_params,
        :request_text_body,
        :request_binary_body,
        :request_body_file_path,
        :request_content_type,
        :request_body_size,
        :request_storage_type,
        :request_is_truncated,
        :status_code,
        :response_headers,
        :response_text_body,
        :response_binary_body,
        :response_body_file_path,
        :response_content_type,
        :response_body_size,
        :response_storage_type,
        :response_is_truncated,
        :response_time_ms,
        :client_ip,
        :user_agent,
        :created_from_request_id,
        :last_staleness_check_at,
        :update_available,
        :last_updated_from_exchange_id,
        :similarity_config,
        :url_pattern_config,
        :ignored_diff_patterns
      ]
    end

    read :list_by_priority do
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end

    read :list_enabled do
      filter expr(enabled == true)
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [priority: :asc, inserted_at: :asc])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can manage all tests
    bypass actor_attribute_equals(:is_super_admin, true) do
      authorize_if always()
    end

    # For create actions, check actor's membership directly
    policy action_type(:create) do
      authorize_if always()
      # The tenant filtering is handled by multitenancy
      # We just need to ensure the user can create in their current tenant
    end

    # Tenant admins and mock admins can update/destroy tests in their tenant
    policy action_type([:update, :destroy]) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    # Log viewers can read tests in their tenant
    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      public? true
      description "Optional name for the test"
    end

    attribute :description, :string do
      public? true
      description "Optional description of what this test is for"
    end

    attribute :type, :atom do
      allow_nil? false
      default :mock
      public? true
      constraints one_of: [:mock, :assert]
      description "Type of test: :mock returns responses, :assert verifies conditions"
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether this test is active"
    end

    attribute :priority, :integer do
      allow_nil? false
      default 100
      public? true
      description "Priority for test ordering (lower numbers = higher priority)"
    end

    attribute :conditions, :map do
      public? true
      default %{}
      description "JSONB field for matching conditions (method, url patterns, headers, etc.)"
    end

    attribute :assertions, :map do
      public? true
      default %{}

      description "JSONB field for assertion configurations (what to verify for assert-type tests)"
    end

    attribute :response_delay_ms, :integer do
      public? true
      default 0
      description "Configurable delay in milliseconds before returning response"
    end

    # Request fields (inherited from Mock)
    attribute :request_headers, :map do
      public? true
      default %{}
      description "Request headers as key-value pairs"
    end

    attribute :query_params, :map do
      public? true
      default %{}
      description "URL query parameters as key-value pairs"
    end

    # Request body storage fields
    attribute :request_text_body, :string do
      public? true
      description "Text-based request body content (for small text bodies)"
    end

    attribute :request_binary_body, :binary do
      public? true
      description "Binary request body content (for small binary bodies)"
    end

    attribute :request_body_file_path, :string do
      public? true
      description "Path to disk file containing large request body content"
    end

    attribute :request_content_type, :string do
      public? true
      description "Content-Type of the request body"
    end

    attribute :request_body_size, :integer do
      public? true
      default 0
      description "Original size of the request body in bytes"
    end

    attribute :request_storage_type, :atom do
      public? true
      description "How the request body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :request_is_truncated, :boolean do
      public? true
      default false
      description "Whether the request body was truncated due to size limits"
    end

    # Response fields
    attribute :status_code, :integer do
      allow_nil? false
      public? true
      description "HTTP status code (200, 404, etc.)"
    end

    attribute :response_headers, :map do
      public? true
      default %{}
      description "Response headers as key-value pairs"
    end

    # Response body storage fields
    attribute :response_text_body, :string do
      public? true
      description "Text-based response body content (for small text bodies)"
    end

    attribute :response_binary_body, :binary do
      public? true
      description "Binary response body content (for small binary bodies)"
    end

    attribute :response_body_file_path, :string do
      public? true
      description "Path to disk file containing large response body content"
    end

    attribute :response_content_type, :string do
      public? true
      description "Content-Type of the response body"
    end

    attribute :response_body_size, :integer do
      public? true
      default 0
      description "Original size of the response body in bytes"
    end

    attribute :response_storage_type, :atom do
      public? true
      description "How the response body is stored: inline_text, inline_binary, or file"
      constraints one_of: [:inline_text, :inline_binary, :file]
    end

    attribute :response_is_truncated, :boolean do
      public? true
      default false
      description "Whether the response body was truncated due to size limits"
    end

    attribute :response_time_ms, :integer do
      public? true
      description "Time taken to receive response in milliseconds"
    end

    # Additional metadata
    attribute :client_ip, :string do
      public? true
      description "IP address of the client making the request"
    end

    attribute :user_agent, :string do
      public? true
      description "User-Agent header value"
    end

    attribute :created_from_request_id, :uuid do
      public? true
      description "ID of the original request this test was created from"
    end

    # Staleness tracking fields
    attribute :last_staleness_check_at, :utc_datetime_usec do
      public? true
      description "Last time this test was checked for staleness/updates"
    end

    attribute :update_available, :boolean do
      public? true
      default false
      description "Whether update candidates are available for this test"
    end

    attribute :last_updated_from_exchange_id, :uuid do
      public? true
      description "ID of the exchange that was used for the last update"
    end

    attribute :similarity_config, :map do
      public? true
      default %{}
      description "Custom similarity matching configuration for this test"
    end

    attribute :url_pattern_config, :map do
      public? true
      default %{}
      description "URL pattern configuration for finding similar exchanges"
    end

    attribute :ignored_diff_patterns, :map do
      public? true
      default %{}

      description """
      Configuration for ignoring specific diff patterns when checking for staleness.

      Structure:
      %{
        "body" => %{
          "ignore_all" => false,
          "ignored_field_patterns" => [
            %{"path" => "$.metadata.timestamp", "reason" => "Dynamic field"}
          ],
          "ignored_size_change_threshold" => 100
        },
        "headers" => %{
          "ignored" => [
            %{"name" => "x-request-id", "change_types" => ["added", "removed", "changed"]}
          ],
          "ignored_patterns" => [
            %{"pattern" => "x-trace-*", "reason" => "All trace headers are dynamic"}
          ]
        },
        "status_code" => %{
          "ignore_changes" => false,
          "ignored_transitions" => [%{"from" => 200, "to" => 201}]
        }
      }
      """
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :executions, ReactiveProxy.Testing.TestExecution do
      public? true
      description "All executions of this test"
    end

    has_many :update_candidates, ReactiveProxy.Testing.TestUpdateCandidate do
      public? true
      description "Available update candidates for this test"
    end
  end

  aggregates do
    count :match_count, :executions do
      public? true
      description "Number of times this test has been executed (calculated on-demand)"
    end

    first :last_execution_result, :executions, :execution_result do
      public? true
      sort inserted_at: :desc
      filter expr(inserted_at >= parent(updated_at))
      description "The result of the most recent execution (after test was updated)"
    end
  end
end
