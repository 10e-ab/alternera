defmodule Alternera.Testing.Simulation do
  @moduledoc """
  A simulation as it is saved: which requests it sends and how many, what
  answers the calls, the environment it runs in and what a run may reach.
  `Testing.Simulator` runs it.

  The two lists are kept as rows of plain values (`Simulation.Rows` says
  what a row holds and refuses any other), in order: the first answer rule
  that matches a call decides. A row names saved requests, mocks and
  pipelines by id. They are read when a run starts, in the simulation's
  tenant, and a run does not start while one of them is gone.

  Nothing of it exists for a tenant with the Simulator feature off
  (`Alternera.TenantFeatures`): `Testing.Simulator.start/2` refuses.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Alternera.Accounts.Validations.EnvironmentInTenant
  alias Alternera.Testing.Simulation.Rows

  @max_duration_s 86_400

  @fields [
    :name,
    :environment_id,
    :duration_seconds,
    :send_rows,
    :answer_rules,
    :rest_mock_ids,
    :allowed_steps,
    :stop_at_failed_percent,
    :playback_speed,
    :repeat,
    :rest_volume,
    :rest_pipeline_id,
    :rest_answer,
    :rest_time_factor,
    :sequence_header,
    :correlation_headers
  ]

  # The window is set by the copy (`Simulator.Recording`), never typed in
  # alone: its fields say what the kept rows are.
  @window [:recorded_from, :recorded_to, :recording, :rest_answer]

  @doc "The longest a run may send, in seconds."
  @spec max_duration_s() :: pos_integer()
  def max_duration_s, do: @max_duration_s

  postgres do
    table "simulations"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :environment, on_delete: :nilify
      reference :created_by, on_delete: :nilify
    end
  end

  code_interface do
    domain Alternera.Testing
    define :list, action: :list
    define :create
    define :update
    define :record_window
    define :destroy
  end

  actions do
    defaults [:read]

    read :list do
      description "The tenant's simulations by name."
      prepare build(sort: [name: :asc, id: :asc])
    end

    create :create do
      primary? true
      accept [:tenant_id | @fields]
      change relate_actor(:created_by, allow_nil?: true, field: :id)
    end

    update :update do
      primary? true
      require_atomic? false
      accept @fields
    end

    update :record_window do
      description "Sets the recorded window and how far its copy has come. The system's alone."
      require_atomic? false
      accept @window
    end

    destroy :destroy do
      primary? true
      require_atomic? false
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action(:record_window) do
      forbid_if always()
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

  validations do
    validate EnvironmentInTenant, on: [:create, :update]
    validate {Rows, field: :send_rows}, on: [:create, :update]
    validate {Rows, field: :answer_rules}, on: [:create, :update]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "What the simulation is listed under; unique in the tenant."
    end

    attribute :duration_seconds, :integer do
      allow_nil? false
      public? true
      default 600
      constraints min: 1, max: @max_duration_s
      description "How long a run sends requests, in seconds."
    end

    attribute :send_rows, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description "What is sent: a saved request, its rate and Volume, and the pipeline that prepares it."
    end

    attribute :answer_rules, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description "What answers, in order: a host and conditions, then mocks or the real system."
    end

    attribute :rest_mock_ids, {:array, :uuid} do
      allow_nil? false
      public? true
      default []

      description "The mocks that may answer a call no rule matches. Empty: such a call fails and is counted."
    end

    attribute :allowed_steps, {:array, :string} do
      allow_nil? false
      public? true
      default []

      description "The pipeline steps that may reach outside in a run, each as pipeline id, a slash and step id."
    end

    attribute :stop_at_failed_percent, :integer do
      allow_nil? false
      public? true
      default 50
      constraints min: 1, max: 100

      description "A run stops by itself when more than this percentage of the last ten seconds' requests failed."
    end

    attribute :recorded_from, :utc_datetime_usec do
      public? true

      description "The start of the recorded window the simulation plays. Empty: it sends saved requests only."
    end

    attribute :recorded_to, :utc_datetime_usec do
      public? true
      description "The end of the recorded window."
    end

    attribute :recording, :map do
      allow_nil? false
      public? true
      default %{}

      description "How far the copy of the window has come and what it holds: status (copying, ready or failed), the counts of requests and calls, and what cannot be sent."
    end

    attribute :playback_speed, :float do
      allow_nil? false
      public? true
      default 1.0
      constraints min: 0.01, max: 1000.0
      description "How many times faster than recorded the window is played."
    end

    attribute :repeat, :integer do
      allow_nil? false
      public? true
      default 1
      constraints min: 1, max: 1000
      description "How many times the window is played, one pass after the other."
    end

    attribute :rest_volume, :float do
      allow_nil? false
      public? true
      default 1.0
      constraints min: 0.0, max: 10_000.0

      description "The Volume of the recorded requests no send row matches. 0 sends none of them."
    end

    attribute :rest_pipeline_id, :uuid do
      public? true
      description "The private pipeline that prepares the recorded requests no send row matches."
    end

    attribute :rest_answer, :string do
      allow_nil? false
      public? true
      default "mock"
      constraints match: ~r/\A(mock|recorded)\z/

      description "What answers a call no rule matches: the mocks in rest_mock_ids, or the recorded answers."
    end

    attribute :rest_time_factor, :float do
      allow_nil? false
      public? true
      default 1.0
      constraints min: 0.0, max: 100.0

      description "For recorded answers to calls no rule matches: the recorded response time is multiplied by this."
    end

    attribute :sequence_header, :string do
      public? true
      constraints max_length: 100, match: ~r/\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/

      description "The request header another system numbers its calls in (1, 2, 2.1), which says which recorded call a call is."
    end

    attribute :correlation_headers, {:array, :string} do
      allow_nil? false
      public? true
      default []

      description "The request headers whose value ties a request to the calls made for it, for systems that pass no trace id on."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :environment, Alternera.Testing.Environment do
      attribute_writable? true
      public? true
      description "The environment a run uses. Empty: the tenant's built-in Saved."
    end

    belongs_to :created_by, Alternera.Accounts.User do
      public? true
    end
  end

  identities do
    identity :unique_name, [:tenant_id, :name]
  end
end
