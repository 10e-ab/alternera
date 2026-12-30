defmodule Alternera.Work.Task do
  @moduledoc """
  One task (plan 072 phase 5). It comes from a request (`intake_id`), a
  system (`system_id`) or nothing, and is given to one of: a user
  (`assignee_user_id`), someone in People without a login
  (`assignee_person_id`), or the assistant (`for_assistant`); or nobody yet.

  `state` is `:not_started`, `:working`, `:waiting` (on someone's answer)
  or `:done`. A task for the assistant keeps the assistant conversation
  that works on it (`conversation_id`, set by `start_task`), and its
  `result`, the assistant's short account of what it did.

  What a task says beyond its line and notes: its `priority`, an
  `estimate_minutes`, its `steps` (`%{"text", "done"}`, ticked as done) and
  the tasks it waits on (`waits_on_ids`, in its own tenant; the tasks it blocks are those that wait on it). Its
  comments and what happened to it are `Work.TaskEntry` rows.

  Every member of the tenant reads the tasks and adds one; a tenant admin, a developer,
  the task's user or the task's creator changes or deletes it. A key is
  held to its own role.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Work,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Work.ChangedNotifier]

  @states [:not_started, :working, :waiting, :done]
  @priorities [:low, :normal, :high]
  @members [:tenant_admin, :developer, :log_viewer]
  @fields [
    :title,
    :notes,
    :intake_id,
    :system_id,
    :alert_id,
    :assignee_user_id,
    :assignee_person_id,
    :for_assistant,
    :due_on,
    :request_version,
    :request_change_id,
    :priority,
    :estimate_minutes,
    :steps,
    :waits_on_ids
  ]

  @in_tenant [
    ids: [
      intake_id: "intakes",
      system_id: "external_systems",
      alert_id: "alerts",
      assignee_person_id: "people",
      waits_on_ids: "work_tasks"
    ],
    members: [:assignee_user_id]
  ]

  postgres do
    table "work_tasks"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :system, on_delete: :delete
      reference :alert, on_delete: :nilify
      reference :assignee_user, on_delete: :nilify
      reference :assignee_person, on_delete: :nilify
      reference :created_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :intake_id]
      index [:tenant_id, :system_id]
      index [:tenant_id, :assignee_user_id]
      index [:tenant_id, :state]
    end
  end

  json_api do
    type "task"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/tasks"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's tasks, the newest first."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [inserted_at: :desc, id: :desc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :add do
      primary? true
      description "Add a task."
      accept @fields
      validate {Alternera.Changes.InTenant, @in_tenant}
      change relate_actor(:created_by, allow_nil?: true)
      change Alternera.Work.Changes.OneAssignee
      change Alternera.Work.Changes.TidyDetails
    end

    create :import do
      description "Recreate a task from an export, as it was."
      accept @fields ++ [:state, :result, :started_at, :done_at, :inserted_at, :created_by_id]
      change Alternera.Work.Changes.OneAssignee
      change Alternera.Work.Changes.TidyDetails
    end

    update :import_update do
      description "Bring a task the tenant already has up to the one in an export (the system actor only)."

      accept (@fields -- [:intake_id, :system_id, :waits_on_ids]) ++
               [:state, :result, :started_at, :done_at, :created_by_id]

      require_atomic? false
      change Alternera.Work.Changes.OneAssignee
      change Alternera.Work.Changes.TidyDetails
    end

    update :edit do
      primary? true

      description "Change what a task says: its title, notes, due date, who it is given to, priority, estimate, steps and what it waits on."

      accept @fields -- [:intake_id, :system_id, :alert_id]
      require_atomic? false
      validate {Alternera.Changes.InTenant, @in_tenant}
      change Alternera.Work.Changes.OneAssignee
      change Alternera.Work.Changes.TidyDetails
    end

    update :set_state do
      description "Move a task to another state; done stamps when, and starting stamps when it started."
      accept [:state, :result]
      require_atomic? false
      change Alternera.Work.Changes.StampState
      change Alternera.Work.Changes.BringRequestUp
    end

    update :attach_conversation do
      description "Keep the assistant conversation that works on the task, and mark it working."
      accept [:conversation_id]
      require_atomic? false
      change set_attribute(:state, :working)
      change Alternera.Work.Changes.StampState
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

    policy action(:add) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action([:import, :import_update]) do
      forbid_if always()
    end

    # A task for the assistant is the assistant's to start and finish.
    policy action([:edit, :set_state, :attach_conversation, :delete]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}

      authorize_if expr(
                     (assignee_user_id == ^actor(:id) or created_by_id == ^actor(:id) or
                        for_assistant == true) and
                       exists(tenant.memberships, user_id == ^actor(:id) and disabled == false)
                   )

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            parents: [
              {Alternera.Intakes.Intake, :intake_id},
              {Alternera.Landscape.ExternalSystem, :system_id}
            ]},
           on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 300, trim?: true, allow_empty?: false
      description "What to do, in a line."
    end

    attribute :notes, :string do
      public? true
      constraints max_length: 20_000
      description "More about it, as prose."
    end

    attribute :for_assistant, :boolean do
      allow_nil? false
      public? true
      default false
      description "Given to the assistant."
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      default :not_started
      constraints one_of: @states
      description "not_started, working, waiting (on someone's answer) or done."
    end

    attribute :due_on, :date do
      public? true
      description "When it is due."
    end

    attribute :priority, :atom do
      allow_nil? false
      public? true
      default :normal
      constraints one_of: @priorities
      description "low, normal or high."
    end

    attribute :estimate_minutes, :integer do
      public? true
      constraints min: 0, max: 100_000
      description "How long it is expected to take, in minutes."
    end

    attribute :steps, {:array, :map} do
      allow_nil? false
      public? true
      default []
      description ~s[What must be true for it to be done: %{"text", "done"} each, in order.]
    end

    attribute :waits_on_ids, {:array, :uuid} do
      allow_nil? false
      public? true
      default []
      description "The tasks that must be done before this one can be."
    end

    attribute :request_version, :integer do
      public? true

      description "The version of its request this task brings what was built up to; made when that version was saved (`Intakes.Versions`)."
    end

    attribute :request_change_id, :uuid do
      public? true
      description "The coming change of its request this task gets ready for, ahead of its day."
    end

    attribute :result, :string do
      public? true
      constraints max_length: 20_000
      description "What came of it: the assistant's account when it finished."
    end

    attribute :conversation_id, :uuid do
      public? true
      description "The assistant conversation that works on the task."
    end

    attribute :started_at, :utc_datetime_usec do
      public? true
      description "When work on it started."
    end

    attribute :done_at, :utc_datetime_usec do
      public? true
      description "When it was done."
    end

    create_timestamp :inserted_at, writable?: true, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake, public?: true
    belongs_to :system, Alternera.Landscape.ExternalSystem, public?: true
    belongs_to :alert, Alternera.Alerts.Alert, public?: true
    belongs_to :assignee_user, Alternera.Accounts.User, public?: true
    belongs_to :assignee_person, Alternera.Landscape.Person, public?: true
    belongs_to :created_by, Alternera.Accounts.User, public?: true

    has_many :time_entries, Alternera.Work.TimeEntry do
      public? true
    end

    has_many :entries, Alternera.Work.TaskEntry do
      public? true
      sort inserted_at: :asc
    end
  end

  @doc "A task's priorities, low to high."
  def priorities, do: @priorities

  @doc "A task's states, in order."
  def states, do: @states

  @doc "The fields a task is added with."
  def fields, do: @fields
end
