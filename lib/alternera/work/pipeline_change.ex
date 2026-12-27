defmodule Alternera.Work.PipelineChange do
  @moduledoc """
  A pipeline revision made for a task: the task (`task_id`), the pipeline
  and the revision it was saved at (`Pipeline.revision`, whose version
  holds the definition).

  A save links its revision to the task it was made for by itself
  (`how: :saved`, `Pipelines.Changes.LinkToTask`, the rule in
  `Work.PipelineChanges.task_for_save/3`); a person links one, or takes a
  link away, afterwards (`how: :by_hand`, `linked_by`), when the save had
  no task or the wrong one. The pipeline's versions are its history and
  are never edited: the link is kept apart from them.

  Every member reads them; a tenant admin or a developer, who edit
  pipelines, links and unlinks.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Work,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Alternera.Work.ChangedNotifier]

  @members [:tenant_admin, :developer, :log_viewer]

  postgres do
    table "work_pipeline_changes"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :task, on_delete: :delete
      reference :pipeline, on_delete: :delete
      reference :linked_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :task_id]
      index [:tenant_id, :pipeline_id, :revision]
    end
  end

  actions do
    defaults [:read]

    create :link do
      primary? true
      description "Link a pipeline revision to the task it was made for."
      accept [:task_id, :pipeline_id, :revision]
      upsert? true
      upsert_identity :one_link
      upsert_fields []
      change set_attribute(:how, :by_hand)
      change relate_actor(:linked_by, allow_nil?: true)
    end

    create :record_save do
      description "Link the revision a save took to the task it was saved for."
      accept [:task_id, :pipeline_id, :revision]
      upsert? true
      upsert_identity :one_link
      upsert_fields []
      change set_attribute(:how, :saved)
    end

    destroy :unlink do
      primary? true
      description "Take a pipeline revision's link to a task away."
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action([:link, :unlink]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action(:record_save) do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :revision, :integer do
      allow_nil? false
      public? true
      constraints min: 1
      description "The pipeline's revision the task's work was saved at."
    end

    attribute :how, :atom do
      allow_nil? false
      public? true
      default :by_hand
      constraints one_of: [:saved, :by_hand]
      description "saved (the save linked it) or by_hand (a person linked it afterwards)."
    end

    create_timestamp :inserted_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :task, Alternera.Work.Task do
      allow_nil? false
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      allow_nil? false
      public? true
      domain Alternera.Pipelines
    end

    belongs_to :linked_by, Alternera.Accounts.User, public?: true
  end

  identities do
    identity :one_link, [:task_id, :pipeline_id, :revision]
  end
end
