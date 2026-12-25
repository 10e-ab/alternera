defmodule Alternera.Alerts.Alert do
  @moduledoc """
  One alert (plan 072 phase 6), about one or more things (`about`,
  `Alerts.About`): systems, a pipeline, an API, a client, or a host nobody
  has named. `title` says what is happening in a sentence, `summary` the
  detail. `raised_by_kind` is `:watch` (a rule of `Alerts.Rules`, named in
  `rule`), `:pipeline` (its name in `raised_by`), `:person` or
  `:assistant`. `key` identifies "the same alert": while one is open with
  the key about the same things (`about_refs`), raising it again adds an
  event instead of a second alert, and the closed ones with the key are
  its Before.

  `state` is `:open` or `:over`; `quiet_until` silences an open alert's
  reminders until then. `holder_id` is who has it. `told` lists who was
  told and why, `%{"name", "why", "how", "at", "person_id", "user_id"}`.

  Every member reads alerts and works on them; deleting one needs a
  tenant admin. `:raise` and `:end` run as the system actor from the
  watcher and the step, and as a member from a page or a key.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @members [:tenant_admin, :developer, :log_viewer]

  postgres do
    table "alerts"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :holder, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :state]
      index [:tenant_id, :key]
      index [:about_refs], using: "GIN", all_tenants?: true
      index [:tenant_id, :opened_at]
    end
  end

  json_api do
    type "alert"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/alerts"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's alerts, the newest first."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [opened_at: :desc, id: :desc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :raise do
      primary? true
      description "Raise an alert about one or more things."

      accept [
        :number,
        :about,
        :about_refs,
        :title,
        :summary,
        :key,
        :raised_by_kind,
        :raised_by,
        :rule,
        :closes_when,
        :told,
        :data,
        :urgency
      ]

      change set_attribute(:opened_at, &DateTime.utc_now/0)
      change set_attribute(:last_seen_at, &DateTime.utc_now/0)
    end

    create :import do
      description "Recreate an alert from an export, as it was."

      accept [
        :number,
        :about,
        :about_refs,
        :title,
        :summary,
        :key,
        :raised_by_kind,
        :raised_by,
        :rule,
        :closes_when,
        :told,
        :data,
        :urgency,
        :state,
        :opened_at,
        :last_seen_at,
        :ended_at,
        :ended_how,
        :quiet_until,
        :holder_id
      ]
    end

    update :import_update do
      description "Bring an alert the tenant already has up to the one in an export (the system actor only)."

      accept [
        :title,
        :summary,
        :closes_when,
        :told,
        :data,
        :urgency,
        :state,
        :last_seen_at,
        :ended_at,
        :ended_how,
        :quiet_until,
        :holder_id
      ]

      require_atomic? false
    end

    update :seen_again do
      description "The same alert was raised again while open; it may be about more things now."
      accept [:summary, :data, :about, :about_refs]
      change set_attribute(:last_seen_at, &DateTime.utc_now/0)
    end

    update :take do
      description "Take the alert, or give it to someone (nil: nobody has it)."
      accept [:holder_id]
    end

    update :quiet do
      description "Keep it quiet until a time."
      accept [:quiet_until]
    end

    update :end do
      description "The alert is over: by itself, by its step, or by hand."
      accept [:ended_how]
      change set_attribute(:state, :over)
      change set_attribute(:ended_at, &DateTime.utc_now/0)
    end

    update :reopen do
      description "Open an alert that is over again."
      change set_attribute(:state, :open)
      change set_attribute(:ended_at, nil)
      change set_attribute(:ended_how, nil)
      change set_attribute(:quiet_until, nil)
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

    policy action([:raise, :seen_again, :take, :quiet, :end, :reopen]) do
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
      description "The tenant's running number, shown as ALR-<n>."
    end

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 300, trim?: true, allow_empty?: false
      description "What is happening, in a sentence."
    end

    attribute :summary, :string do
      public? true
      constraints max_length: 4000
      description "The detail: what is affected, since when, the error."
    end

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "What makes it the same alert: one open alert per key and things it is about."
    end

    attribute :about, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description ~s(What it is about: %{"kind", "ref", "name"}, kind system, host, pipeline, api or client.)
    end

    attribute :about_refs, {:array, :string} do
      allow_nil? false
      public? true
      default []

      description "The things as sorted kind:ref strings: the same alert, and the alerts about one thing."
    end

    attribute :raised_by_kind, :atom do
      allow_nil? false
      public? true
      default :person
      constraints one_of: [:watch, :pipeline, :person, :assistant]
      description "watch (a rule), pipeline (its Raise an alert step), person or assistant."
    end

    attribute :raised_by, :string do
      public? true
      constraints max_length: 200
      description "The pipeline's name, or the person who raised it."
    end

    attribute :rule, :string do
      public? true
      constraints max_length: 60

      description "The rule that raised it: a watched rule's id (`Alerts.Rules`), or own: and an own rule's id."
    end

    attribute :urgency, :atom do
      allow_nil? false
      public? true
      default :normal
      constraints one_of: [:low, :normal, :high]
      description "How urgent: low is shown only in Alternera, normal and high are told."
    end

    attribute :closes_when, :string do
      public? true
      constraints max_length: 300
      description "When it is over, in words."
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :open
      constraints one_of: [:open, :over]
    end

    attribute :told, {:array, :map} do
      allow_nil? false
      public? true
      default []
      description ~s(Who was told, why and how: %{"name", "why", "how", "at"}.)
    end

    attribute :data, :map do
      allow_nil? false
      public? true
      default %{}
      description "Figures behind it (calls, failed, typical ms)."
    end

    attribute :opened_at, :utc_datetime_usec, public?: true
    attribute :last_seen_at, :utc_datetime_usec, public?: true
    attribute :ended_at, :utc_datetime_usec, public?: true

    attribute :ended_how, :string do
      public? true
      constraints max_length: 2000
      description "How it ended."
    end

    attribute :quiet_until, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :holder, Alternera.Accounts.User, public?: true

    has_many :events, Alternera.Alerts.AlertEvent do
      public? true
      sort at: :asc
    end
  end

  identities do
    identity :number_in_tenant, [:tenant_id, :number]
  end
end
