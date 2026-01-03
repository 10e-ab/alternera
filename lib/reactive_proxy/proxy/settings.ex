defmodule ReactiveProxy.Proxy.Settings do
  @moduledoc """
  Settings for the proxy application including data masking configuration.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "settings"
    repo ReactiveProxy.Repo
  end

  code_interface do
    domain ReactiveProxy.Proxy
    define :create
    define :read
    define :update
    define :destroy
    define :get_current, action: :get_current
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true

      accept [
        :mask_headers,
        :mask_query_params,
        :mask_body_patterns,
        :allow_filter_on_masked_data,
        :auto_pause_on_expand,
        :timezone,
        :ignored_hosts,
        :redaction_enabled,
        :redact_headers,
        :redact_query_params,
        :redact_body_patterns
      ]
    end

    update :update do
      primary? true

      accept [
        :mask_headers,
        :mask_query_params,
        :mask_body_patterns,
        :allow_filter_on_masked_data,
        :auto_pause_on_expand,
        :timezone,
        :ignored_hosts,
        :redaction_enabled,
        :redact_headers,
        :redact_query_params,
        :redact_body_patterns
      ]
    end

    read :get_current do
      description "Get the current settings (there should only be one record)"
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy always() do
      authorize_if always()
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :mask_headers, {:array, :string} do
      description "List of header names that should be masked in the UI"
      default []
    end

    attribute :mask_query_params, {:array, :string} do
      description "List of query parameter names that should be masked in the UI"
      default []
    end

    attribute :mask_body_patterns, {:array, :string} do
      description "List of regex patterns for masking data in request/response bodies"
      default []
    end

    attribute :allow_filter_on_masked_data, :boolean do
      description "Allow filtering/searching on masked headers and query parameters"
      default false
    end

    attribute :auto_pause_on_expand, :boolean do
      description "Automatically pause updates when rows are expanded in the monitor"
      default false
    end

    attribute :timezone, :string do
      description "Timezone for displaying timestamps in the monitor"
      default "UTC"
      constraints max_length: 100
    end

    attribute :ignored_hosts, {:array, :string} do
      description "List of hostnames that should be passed through without SSL interception or recording"
      default []
    end

    attribute :redaction_enabled, :boolean do
      description "Enable permanent redaction of sensitive data before storage"
      default false
    end

    attribute :redact_headers, {:array, :string} do
      description "List of header names that should be permanently redacted before storage"
      default []
    end

    attribute :redact_query_params, {:array, :string} do
      description "List of query parameter names that should be permanently redacted before storage"
      default []
    end

    attribute :redact_body_patterns, {:array, :string} do
      description "List of regex patterns for permanently redacting data from request/response bodies before storage"
      default []
    end

    create_timestamp :created_at
    update_timestamp :updated_at
  end
end
