defmodule Alternera.Intakes.IntakeEvent do
  @moduledoc """
  One entry of an intake's history (spec 071, FR-009): the intake was
  created, moved from one status to another (with the note that went with
  it), had answers changed after it left draft (`details` holds each
  changed answer's before and after), was assigned, gained or lost a
  link, was estimated by its builder (`details` holds the estimate, or it
  before and after a change), was confirmed by its requester once built,
  or was brought in or up to date by an import (`ExportImport.ImportedBy`).

  Written only by the intake's and the link's own actions
  (`Changes.RecordEvent`, `IntakeLink`), as the system actor, so the
  history cannot be edited; every member reads it.
  """

  alias Alternera.Intakes.Flow

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Intakes,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource],
    notifiers: [Alternera.Intakes.ChangedNotifier]

  @kinds [
    :created,
    :status,
    :answers_changed,
    :assigned,
    :linked,
    :unlinked,
    :estimated,
    :estimate_changed,
    :estimate_accepted,
    :confirmed,
    :tests_agreed,
    :imported
  ]

  @doc "The kinds of entry."
  def kinds, do: @kinds

  postgres do
    table "intake_events"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :intake, on_delete: :delete
      reference :actor, on_delete: :nilify
    end

    custom_indexes do
      index [:intake_id, :inserted_at]
    end
  end

  json_api do
    type "request_event"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/request-events"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The history of the requests: status changes, assignments and links, the oldest first."
      prepare build(sort: [inserted_at: :asc, id: :asc])
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true

      accept [
        :intake_id,
        :kind,
        :from_status,
        :to_status,
        :note,
        :details,
        :actor_id,
        :inserted_at
      ]
    end

    destroy :destroy do
      primary? true

      description "Remove an entry (the system actor only): an import that brings a request up to date replaces its history with the file's."
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if action_type(:read)
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :destroy]) do
      forbid_if always()
    end
  end

  changes do
    change {Alternera.Changes.TouchParent, parents: [{Alternera.Intakes.Intake, :intake_id}]},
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
    end

    attribute :from_status, :atom do
      allow_nil? true
      public? true
      constraints one_of: Flow.statuses()
    end

    attribute :to_status, :atom do
      allow_nil? true
      public? true
      constraints one_of: Flow.statuses()
    end

    attribute :note, :string do
      allow_nil? true
      public? true
      constraints max_length: 4000
    end

    attribute :details, :map do
      allow_nil? false
      default %{}
      public? true

      description "answers_changed: key to %{from, to}; assigned: the assignee's name; " <>
                    "linked/unlinked: kind and name; estimated: the estimate; " <>
                    "estimate_changed: %{from, to}; confirmed: the built revision; " <>
                    "status: sent_back, the build that did not work, when it was sent back."
    end

    attribute :inserted_at, :utc_datetime_usec do
      allow_nil? false
      default &DateTime.utc_now/0
      public? true
      writable? true
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :intake, Alternera.Intakes.Intake do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :actor, Alternera.Accounts.User do
      allow_nil? true
      public? true
      attribute_writable? true
    end
  end
end
