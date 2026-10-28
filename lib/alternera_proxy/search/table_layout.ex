defmodule AlterneraProxy.Search.TableLayout do
  @moduledoc """
  A named choice of the Search results table's columns: which columns show,
  in what order, and how wide each one is.

  A layout belongs to one Search type (`search_type`, a
  `AlterneraProxy.Search.Types` id), because each type has its own
  columns. `columns` is the ordered list of the columns that show, each a
  map `%{"key" => key, "width" => pixels | nil}`; a column left out is
  hidden, and a nil width leaves the column at its natural width. One
  column fills the width the others leave (`fill_column`, or the type's
  default), and `fit` says what happens when the fixed widths do not fit
  the window: `window` shrinks them in proportion toward a floor, `scroll`
  keeps them and scrolls the table sideways. The keys
  are the table's `data-col-id`s; this resource checks only their shape, and
  the page drops a key its type does not know.

  Layouts are owned and shared the way saved searches are: the owner may
  change or delete one, and a `shared` layout is readable by every member
  of the tenant. A saved search links to a layout (`SavedSearch.table_layout_id`,
  nilified when the layout goes), and each user may name one layout per type
  as their default (`TableLayoutDefault`, deleted with the layout).
  """

  use Ash.Resource,
    domain: AlterneraProxy.Search,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "table_layouts"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :user, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id, :search_type]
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
      primary? true
      accept [:name, :search_type, :columns, :shared, :fit, :fill_column]
      change relate_actor(:user)
      change AlterneraProxy.Search.Changes.NormalizeLayoutColumns
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :columns, :shared, :fit, :fill_column]
      change AlterneraProxy.Search.Changes.NormalizeLayoutColumns
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # The owner's own layouts, and the tenant's shared ones.
    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))

      authorize_if expr(
                     shared == true and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )
    end

    # The creating user becomes the owner (`relate_actor/1`).
    policy action_type(:create) do
      authorize_if actor_present()
    end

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
      public? true
      constraints min_length: 1, max_length: 255
    end

    attribute :search_type, :string do
      allow_nil? false
      public? true
      default "http"
    end

    attribute :columns, {:array, :map} do
      allow_nil? false
      public? true
      default []
    end

    attribute :shared, :boolean do
      allow_nil? false
      public? true
      default false
    end

    # How the columns meet the window: "window" shrinks the fixed columns
    # toward a floor when they do not fit, "scroll" keeps their widths and
    # scrolls the table sideways.
    attribute :fit, :string do
      allow_nil? false
      public? true
      default "window"
      constraints match: ~r/\A(window|scroll)\z/
    end

    # The column that takes the width the others leave; nil: the type's
    # default fill column.
    attribute :fill_column, :string do
      allow_nil? true
      public? true
      constraints match: ~r/\A[a-z0-9][a-z0-9-]{0,63}\z/
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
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
  end
end
