defmodule Alternera.Work.TaskEntry do
  @moduledoc """
  One line of a task's comments and activity, oldest first on its page:
  a comment someone wrote (`kind: :comment`), or something that happened
  to the task, recorded by `Work.Tasks` as it happens: `:added`, `:given`
  (to someone else), `:due` (a new due date), `:state` (started, waiting,
  done, opened again) and `:reminded`. `text` is the comment, or the
  activity said in words; a reply to a comment keeps it as `parent_id`; `author_name` keeps who did it as they were
  named then, and `user_id` the login when there was one.

  Every member reads them and comments; an entry is never changed, and it
  goes with its task.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Work,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Work.ChangedNotifier]

  @members [:tenant_admin, :developer, :log_viewer]
  @kinds [:comment, :added, :given, :due, :state, :reminded]

  postgres do
    table "work_task_entries"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :task, on_delete: :delete
      reference :user, on_delete: :nilify
      reference :parent, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id, :task_id]
    end
  end

  json_api do
    type "task_entry"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/task-entries"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "Comments on the tasks and what happened to them, the oldest first."
      prepare build(sort: [inserted_at: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :record do
      primary? true
      description "Write a comment on a task, or record something that happened to it."
      accept [:task_id, :kind, :text, :author_name, :parent_id]
      change relate_actor(:user, allow_nil?: true)
    end

    create :import do
      description "Recreate an entry from an export, as it was."
      accept [:task_id, :kind, :text, :author_name, :parent_id, :user_id, :inserted_at]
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

    policy action(:record) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action(:import) do
      forbid_if always()
    end
  end

  changes do
    change {Alternera.Changes.TouchParent,
            via: {Alternera.Work.Task, :task_id},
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

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
      description "comment, or what happened: added, given, due, state, reminded."
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints max_length: 20_000, trim?: true, allow_empty?: false
      description "The comment, or what happened, in words."
    end

    attribute :author_name, :string do
      public? true
      constraints max_length: 300
      description "Who wrote it or did it, as they were named then."
    end

    create_timestamp :inserted_at, writable?: true, public?: true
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

    belongs_to :user, Alternera.Accounts.User, public?: true

    belongs_to :parent, __MODULE__ do
      public? true
      description "The comment this one replies to."
    end
  end

  @doc "The kinds of entry."
  def kinds, do: @kinds
end
