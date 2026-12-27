defmodule Alternera.Work.TimeEntry do
  @moduledoc """
  Time a person spent on a task (plan 072 phase 5), recorded when they
  finish it or later: `minutes`, who (`user_id`), and an optional note. The
  assistant's time is not recorded here: it is read from its conversation
  (`Work.Tasks.agent_minutes/2`).

  Every member reads them; the member who recorded one, a tenant admin or a
  developer deletes it.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Work,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Work.ChangedNotifier]

  @members [:tenant_admin, :developer, :log_viewer]

  postgres do
    table "work_time_entries"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :task, on_delete: :delete
      reference :user, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :task_id]
    end
  end

  json_api do
    type "time_entry"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/time-entries"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "Time recorded on the tasks, the oldest first."
      prepare build(sort: [inserted_at: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :record do
      primary? true
      description "Record minutes spent on a task."
      accept [:task_id, :minutes, :note]
      change relate_actor(:user, allow_nil?: true)
    end

    create :import do
      description "Recreate a time entry from an export."
      accept [:task_id, :minutes, :note, :user_id, :inserted_at]
    end

    destroy :delete do
      primary? true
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

    policy action(:record) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: @members}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: @members}
    end

    policy action(:import) do
      forbid_if always()
    end

    policy action(:delete) do
      authorize_if expr(user_id == ^actor(:id))
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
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

    attribute :minutes, :integer do
      allow_nil? false
      public? true
      constraints min: 1, max: 100_000
      description "Minutes spent."
    end

    attribute :note, :string do
      public? true
      constraints max_length: 2000
      description "What the time went on."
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
  end
end
