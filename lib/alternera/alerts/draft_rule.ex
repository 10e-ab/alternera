defmodule Alternera.Alerts.DraftRule do
  @moduledoc """
  A change to one of a pipeline's own alert rules (`Alerts.OwnRule`), kept
  with a request's draft of that pipeline (`Pipelines.RequestDraft`) until it
  goes live. The rule itself is not touched before that, so nothing here is
  counted and nothing raises an alert. `Alerts.DraftRules` reads and writes
  these rows.

    * `kind`: `:add` (`rule_id` is the id the rule will have), `:change` or
      `:remove`.
    * `base`: the live rule's fields when the change was made, `fields`
      those the draft sets (all of a new rule's), both as JSON.
    * `environment_id`: the environment the change gives the rule (a new
      rule's, nil for Live), so that the change goes when that environment
      does. Nil too for a change that gives none: the rule's own counts then
      (`DraftRules`). The change goes live with the pipeline there.
    * `request_draft_id`: the draft, until it is put into its pipeline. Then
      `revision` is the pipeline's revision it was saved as, and the row
      waits until the environment runs that one or a later. `put_in_at` is
      when that was: changes of one rule go live in that order.

  A row goes with its draft, its pipeline and its environment, and once it is
  live.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @fields [
    :pipeline_id,
    :request_draft_id,
    :rule_id,
    :kind,
    :name,
    :environment_id,
    :base,
    :fields,
    :changed_by
  ]

  postgres do
    table "alert_draft_rules"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :pipeline, on_delete: :delete
      reference :request_draft, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id, :pipeline_id]
      index [:environment_id], all_tenants?: true
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept @fields
    end

    update :update do
      primary? true
      accept [:kind, :name, :environment_id, :base, :fields, :changed_by]
    end

    update :wait do
      description "The draft was put into its pipeline: the change waits for that revision to go live."
      accept [:revision, :request_title]
      change set_attribute(:request_draft_id, nil)
      change set_attribute(:put_in_at, &DateTime.utc_now/0)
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
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Who may work on a draft of the pipeline prepares its rules' changes;
    # making them live is a tenant admin's (`DraftRules.settle/3`).
    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :developer]
                     )
                   )
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :rule_id, :uuid, allow_nil?: false, public?: true

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:add, :change, :remove]
    end

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "The rule's name with the change, for a message that names it."
    end

    # A plain id, as `OwnRule`'s: the foreign key is in the migration.
    attribute :environment_id, :uuid, public?: true

    attribute :base, :map, allow_nil?: false, public?: true, default: %{}
    attribute :fields, :map, allow_nil?: false, public?: true, default: %{}

    attribute :revision, :integer do
      public? true
      description "The pipeline's revision the change waits for; nil while it is in a draft."
    end

    attribute :put_in_at, :utc_datetime_usec, public?: true
    attribute :request_title, :string, public?: true, constraints: [max_length: 500]
    attribute :changed_by, :string, public?: true, constraints: [max_length: 200]

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      allow_nil? false
      public? true
      attribute_writable? true
      domain Alternera.Pipelines
    end

    belongs_to :request_draft, Alternera.Pipelines.RequestDraft do
      public? true
      attribute_writable? true
      domain Alternera.Pipelines
    end
  end

  identities do
    identity :unique_rule, [:request_draft_id, :rule_id] do
      message "the draft already changes this rule"
    end
  end
end
