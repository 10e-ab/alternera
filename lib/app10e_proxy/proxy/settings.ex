defmodule App10eProxy.Proxy.Settings do
  @moduledoc """
  Settings for the proxy application including data masking configuration.
  """

  use Ash.Resource,
    domain: App10eProxy.Proxy,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "settings"
    repo App10eProxy.Repo
  end

  code_interface do
    domain App10eProxy.Proxy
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
        :auto_pause_on_expand
      ]
    end

    update :update do
      primary? true

      accept [
        :mask_headers,
        :mask_query_params,
        :mask_body_patterns,
        :allow_filter_on_masked_data,
        :auto_pause_on_expand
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

    create_timestamp :created_at
    update_timestamp :updated_at
  end
end
