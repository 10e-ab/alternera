defmodule AlterneraProxy.Search.SavedSearch do
  @moduledoc """
  Represents a saved search query that users can store, load, and reuse.

  Saved searches store the complete query structure in JSON format along with
  metadata like name and description.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Search,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "saved_searches"
    repo AlterneraProxy.Repo

    references do
      reference :table_layout, on_delete: :nilify
    end
  end

  code_interface do
    define :create
    define :update
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :name,
        :description,
        :query_structure,
        :search_mode,
        :simple_query,
        :search_type,
        :tenant_id,
        :user_id,
        :shared,
        :table_layout_id
      ]
    end

    update :update do
      accept [
        :name,
        :description,
        :query_structure,
        :search_mode,
        :simple_query,
        :search_type,
        :shared,
        :table_layout_id
      ]
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can do everything
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users can read their own searches or shared searches in their tenant
    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))

      authorize_if expr(
                     shared == true and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end

    # Any authenticated user in the tenant can create searches
    policy action_type(:create) do
      authorize_if actor_present()
    end

    # Only the owner can update/delete their searches
    policy action_type([:update, :destroy]) do
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      constraints min_length: 1, max_length: 255
    end

    attribute :description, :string do
      allow_nil? true
      constraints max_length: 1000
    end

    # Store the query structure as JSON
    attribute :query_structure, :map do
      allow_nil? false
    end

    # Store search mode (simple or advanced)
    attribute :search_mode, :string do
      allow_nil? false
      default "advanced"
    end

    # Optional: simple search query string
    attribute :simple_query, :string do
      allow_nil? true
    end

    # The traffic type this search runs over: a Search type id
    # (`AlterneraProxy.Search.Types.all/0`).
    attribute :search_type, :string do
      allow_nil? false
      default "http"
      public? true

      description "The traffic type this search runs over: http, websocket_messages, " <>
                    "websocket_sessions, ssl_errors, inbound_connections, outbound_connections " <>
                    "or pipeline_executions"
    end

    # Track which tenant this search belongs to
    attribute :tenant_id, :uuid do
      allow_nil? false
    end

    # Track which user created this search (for personal searches)
    attribute :user_id, :uuid do
      allow_nil? true
    end

    # Whether this search is shared with all users in the tenant
    attribute :shared, :boolean do
      allow_nil? false
      default false
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? false
    end

    belongs_to :user, AlterneraProxy.Accounts.User do
      allow_nil? true
      attribute_writable? false
    end

    # The columns the search opens with (`TableLayout`); nil, or a layout
    # the viewer may not read, leaves the viewer's own default.
    belongs_to :table_layout, AlterneraProxy.Search.TableLayout do
      allow_nil? true
      attribute_writable? true
      public? true
    end
  end
end
