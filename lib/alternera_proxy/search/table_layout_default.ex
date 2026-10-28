defmodule AlterneraProxy.Search.TableLayoutDefault do
  @moduledoc """
  The table layout a user's Search page opens with, one per user, tenant
  and Search type. The layout may be the user's own or one shared in the
  tenant; the row goes when the layout does, and the page then falls back
  to the built-in columns.

  `:set` is an upsert on the user and type, so naming a new default replaces
  the old one. The user is always the actor: nobody sets another user's
  default.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Search,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "table_layout_defaults"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :user, on_delete: :delete
      reference :table_layout, on_delete: :delete
    end
  end

  code_interface do
    define :set, args: [:search_type, :table_layout_id]
    define :destroy
  end

  actions do
    defaults [:read, :destroy]

    create :set do
      accept [:search_type, :table_layout_id]
      upsert? true
      upsert_identity :unique_user_type
      upsert_fields [:table_layout_id, :updated_at]
      change set_attribute(:user_id, actor(:id))
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))
    end

    # `:set` writes the actor's own id, so any signed-in user may call it.
    policy action_type(:create) do
      authorize_if actor_present()
    end

    policy action_type(:destroy) do
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :search_type, :string do
      allow_nil? false
      public? true
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
    end

    attribute :user_id, :uuid do
      allow_nil? false
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? false
      define_attribute? false
    end

    belongs_to :user, AlterneraProxy.Accounts.User do
      allow_nil? false
      attribute_writable? false
      define_attribute? false
    end

    belongs_to :table_layout, AlterneraProxy.Search.TableLayout do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_user_type, [:user_id, :search_type]
  end
end
