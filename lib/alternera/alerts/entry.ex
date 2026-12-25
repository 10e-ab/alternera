defmodule Alternera.Alerts.Entry do
  @moduledoc """
  An entry of "Solved before", the knowledge base for alerts (plan 072
  phase 7): what goes wrong on a system, why, what ended it, and what not
  to do, so the next person finds it fast. Shown as `KB-<n>`.

  The assistant writes most entries: when an alert is over it drafts one
  (`state: :draft`, `drafted: true`, `from_alert_id`), or proposes
  `additions` to a published one (each `%{"id", "section", "text",
  "source"}`), and a person checks it: takes or leaves each addition and
  publishes (`checked_by_id`, `checked_at`). Writing one by hand works the
  same way.

  The five sections are `recognise` (how to recognise it), `why`,
  `todo` (what to do, one step a line), `not_to_do` and `over_when` (how
  you know it is over). `shows_on` lists the alert keys it shows on, on
  its system; it is also found by its words. `uses` records each time it
  was shown on an alert and whether it helped (`%{"alert_id", "label",
  "title", "opened_at", "lasted", "helped", "who"}`), `history` how it
  changed (`%{"at", "text", "how"}`).

  Every member reads and writes entries and checks them; deleting one
  needs a tenant admin.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @members [:tenant_admin, :developer, :log_viewer]
  @sections [:recognise, :why, :todo, :not_to_do, :over_when]
  @fields [:title, :summary, :system_id, :shows_on | @sections]

  @doc "The five sections, in the order the page shows them."
  def sections, do: @sections

  postgres do
    table "alert_entries"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :system, on_delete: :nilify
      reference :from_alert, on_delete: :nilify
      reference :checked_by, on_delete: :nilify
      reference :written_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :system_id]
      index [:tenant_id, :state]
    end
  end

  json_api do
    type "solved_before_entry"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/solved-before"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "What solved an alert before, the newest first."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [number: :desc, id: :desc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :write do
      primary? true
      description "Write an entry, or draft one."
      accept @fields ++ [:number, :drafted, :from_alert_id, :additions, :history]
      change relate_actor(:written_by, allow_nil?: true)
    end

    create :import do
      description "Recreate an entry from an export, as it was."

      accept @fields ++
               [
                 :number,
                 :state,
                 :drafted,
                 :from_alert_id,
                 :additions,
                 :history,
                 :uses,
                 :checked_at,
                 :checked_by_id,
                 :written_by_id
               ]
    end

    update :import_update do
      description "Bring an entry the tenant already has up to the one in an export (the system actor only)."

      accept @fields ++
               [
                 :state,
                 :drafted,
                 :from_alert_id,
                 :additions,
                 :history,
                 :uses,
                 :checked_at,
                 :checked_by_id,
                 :written_by_id
               ]

      require_atomic? false
    end

    update :edit do
      primary? true
      description "Change an entry's words, system or where it shows."
      accept @fields ++ [:additions, :history, :from_alert_id, :drafted]
      require_atomic? false
    end

    update :publish do
      description "A person checked it: it is published."
      accept [:history, :additions]
      require_atomic? false
      change set_attribute(:state, :published)
      change set_attribute(:checked_at, &DateTime.utc_now/0)
      change relate_actor(:checked_by)
    end

    update :record_use do
      description "It was shown on an alert, and helped or not."
      accept [:uses]
      require_atomic? false
    end

    destroy :delete do
      primary? true
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action([:write, :edit, :publish, :record_use]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action([:import, :import_update]) do
      forbid_if always()
    end

    policy action(:delete) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :number, :integer do
      allow_nil? false
      public? true
      description "The tenant's running number, shown as KB-<n>."
    end

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 300, trim?: true, allow_empty?: false
      description "What goes wrong, in a sentence."
    end

    attribute :summary, :string do
      public? true
      constraints max_length: 2000
    end

    for section <- @sections do
      attribute section, :string do
        public? true
        constraints max_length: 20_000
      end
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :draft
      constraints one_of: [:draft, :published]
    end

    attribute :drafted, :boolean do
      allow_nil? false
      public? true
      default false
      description "The assistant drafted it."
    end

    attribute :shows_on, {:array, :string} do
      allow_nil? false
      public? true
      default []
      description "The alert keys it shows on, on its system."
    end

    attribute :additions, {:array, :map}, allow_nil?: false, public?: true, default: []
    attribute :uses, {:array, :map}, allow_nil?: false, public?: true, default: []
    attribute :history, {:array, :map}, allow_nil?: false, public?: true, default: []
    attribute :checked_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :system, Alternera.Landscape.ExternalSystem, public?: true
    belongs_to :from_alert, Alternera.Alerts.Alert, public?: true
    belongs_to :checked_by, Alternera.Accounts.User, public?: true
    belongs_to :written_by, Alternera.Accounts.User, public?: true
  end

  identities do
    identity :number_in_tenant, [:tenant_id, :number]
  end
end
