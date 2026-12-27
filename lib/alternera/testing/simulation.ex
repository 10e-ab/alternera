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
    :stop_at_failed_percent
  ]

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
