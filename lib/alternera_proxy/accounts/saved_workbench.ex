defmodule AlterneraProxy.Accounts.SavedWorkbench do
  @moduledoc """
  A named Workbench a user keeps in a tenant ("erp", "google"): what the
  Workbench's tabs were when last changed, so the user can switch to it
  again, in this browser tab or another, later or after signing in again
  (`AlterneraProxyWeb.Workbench.Saved`, `docs/WORKBENCH_SESSIONS_DESIGN.md`).

  `snapshot` is what the browser keeps across a reload
  (`AlterneraProxyWeb.Workbench.Tabs.to_storage/1`): each tab's key, tenant
  and pane, the layout of the panes and which tab each pane selects. No
  content: a tab is read again from its key when the Workbench is shown,
  and an editor's unsaved work is its own draft row (`Editing.Session`).

  Personal: only its owner reads or changes it.
  """

  use Ash.Resource,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "saved_workbenches"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :user, on_delete: :delete
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:name, :snapshot]
      change set_attribute(:user_id, actor(:id))
      change set_attribute(:last_opened_at, &DateTime.utc_now/0)
    end

    update :rename do
      accept [:name]
    end

    update :save_snapshot do
      accept [:snapshot]
    end

    # Shown in a browser tab: the switcher lists the latest first.
    update :touch do
      accept []
      change set_attribute(:last_opened_at, &DateTime.utc_now/0)
    end
  end

  policies do
    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))
    end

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
      constraints min_length: 1, max_length: 60, trim?: true
    end

    attribute :snapshot, :map do
      allow_nil? false
      default %{}
    end

    attribute :last_opened_at, :utc_datetime_usec do
      allow_nil? false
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
  end

  identities do
    identity :unique_name_per_user, [:tenant_id, :user_id, :name]
  end
end
