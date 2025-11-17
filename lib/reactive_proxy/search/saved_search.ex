defmodule ReactiveProxy.Search.SavedSearch do
  @moduledoc """
  Represents a saved search query that users can store, load, and reuse.

  Saved searches store the complete query structure in JSON format along with
  metadata like name and description.
  """

  use Ash.Resource,
    domain: ReactiveProxy.Search,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "saved_searches"
    repo ReactiveProxy.Repo
  end

  code_interface do
    define :create
    define :update
    define :read
    define :destroy
    define :by_id, action: :read, get_by: [:id]
    define :for_tenant, action: :read, args: [:tenant_id]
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
        :tenant_id,
        :user_id,
        :shared
      ]
    end

    update :update do
      accept [:name, :description, :query_structure, :search_mode, :simple_query, :shared]
    end
  end

  validations do
    validate present(:name)
    validate present(:query_structure)
    validate present(:tenant_id)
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
end
