defmodule Alternera.Testing.SimulationRun do
  @moduledoc """
  One run of a simulation: what it was set up with when it started, how it
  went and how it ended.

  `Testing.Simulator.Run` owns the run while it goes and writes the row every
  few seconds, so the page of a finished run needs nothing in memory. A row
  still `:running` whose node is gone is one the node's stop interrupted
  (`Testing.Simulator.sweep_interrupted/0`).

  The setup is a copy: names, rates and rules as they were, never the content
  of a saved request, which may hold secrets. Only the simulator writes a run.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @statuses [:running, :finished, :stopped, :failing, :interrupted]

  postgres do
    table "simulation_runs"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :simulation, on_delete: :delete
      reference :started_by, on_delete: :nilify
    end

    custom_indexes do
      index [:tenant_id, :simulation_id, :started_at], name: "simulation_runs_simulation_idx"

      # The check every minute for runs a stopped node left behind.
      index [:updated_at],
        where: "status = 'running'",
        name: "simulation_runs_running_idx",
        all_tenants?: true
    end
  end

  code_interface do
    domain Alternera.Testing
    define :list_for, action: :for_simulation, args: [:simulation_id]
    define :create
    define :record
  end

  actions do
    defaults [:read, :destroy]

    read :for_simulation do
      description "A simulation's runs, newest first."
      argument :simulation_id, :uuid, allow_nil?: false
      filter expr(simulation_id == ^arg(:simulation_id))
      prepare build(sort: [started_at: :desc, id: :desc])
      pagination offset?: true, default_limit: 25, required?: false
    end

    read :interrupted do
      description "Runs of any tenant that say they go but were not written since `before`."
      multitenancy :allow_global
      argument :before, :utc_datetime_usec, allow_nil?: false
      filter expr(status == :running and updated_at < ^arg(:before))
    end

    create :create do
      primary? true

      accept [
        :id,
        :tenant_id,
        :simulation_id,
        :started_by_id,
        :setup,
        :node,
        :started_at,
        :totals
      ]
    end

    update :record do
      primary? true
      require_atomic? false
      accept [:status, :stop_reason, :finished_at, :totals, :series]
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

    policy action_type([:create, :update, :destroy]) do
      forbid_if always()
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id, writable?: true

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :running
      constraints one_of: @statuses

      description "running; finished; stopped by a person; failing, stopped by itself; interrupted by a restart."
    end

    attribute :stop_reason, :string do
      public? true
      constraints max_length: 1000
      description "Why the run ended before its time, in words."
    end

    attribute :setup, :map do
      allow_nil? false
      public? true
      description "What the run was started with: its rows and rules by name, as they were then."
    end

    attribute :node, :string do
      allow_nil? false
      description "The node that runs it."
    end

    attribute :started_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :finished_at, :utc_datetime_usec, public?: true

    attribute :totals, :map do
      allow_nil? false
      public? true
      default %{}

      description "The counts and times of each send row, rule and call, and what held the run back."
    end

    attribute :series, {:array, :map} do
      allow_nil? false
      public? true
      default []
      description "The counts over time, in at most a few hundred steps."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :simulation, Alternera.Testing.Simulation do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :started_by, Alternera.Accounts.User do
      attribute_writable? true
      public? true
    end
  end
end
