defmodule Alternera.Alerts.OwnRule do
  @moduledoc """
  A tenant's own alert rule: a condition on the calls to one system, or to
  every system, counted live as calls finish (`Alternera.CallCounts`) and
  checked by `Alerts.Watcher` like the watched rules.

  Which calls: those of one environment (`environment_id`, nil for Live,
  the requests that run in none; `Proxy.RequestEnvironment`), and of
  those what they go to or come from (`scope`): `:system`
  (`system_id`), `:host` (a host nobody has named, `ref`), `:api` (an API
  the tenant publishes, `ref` its id), `:client` (`ref`), `:pipeline`
  (`ref`) or `:all` (all traffic), with `ref_name` the name it had when
  picked; and `conditions`, the match conditions pipelines, mocks and spies are
  written in and `Alternera.Matching` evaluates: all of them hold, none
  for every call. Only the types `condition_types/0` names are kept: the
  host is the system's, and neither the body nor a client's groups and
  scopes are at hand when a call is counted. When it is raised: `compare`
  (`more` or `fewer`) than `amount` calls, or percent of the calls
  (`unit`), that are `answer`: `status` (answered `status`), `4xx`, `5xx`,
  `refused` (no answer), `slower` (took longer than `slower_ms`) or `any`
  (made at all), over the last `window` minutes. It is over after
  `over_after` minutes without the condition. `text` is what the alert
  says, with `{count}`, `{calls}`, `{minutes}` and `{system}` filled in.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Alerts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @members [:tenant_admin, :developer, :log_viewer]

  @fields [
    :name,
    :environment_id,
    :scope,
    :system_id,
    :ref,
    :ref_name,
    :made_by,
    :conditions,
    :compare,
    :amount,
    :unit,
    :answer,
    :status,
    :slower_ms,
    :window,
    :over_after,
    :text,
    :enabled,
    :tell,
    :urgency,
    :quiet_from,
    :quiet_to
  ]

  @condition_types ~w(path url method header headers query protocol port client_ip client)

  @doc """
  The condition types an own rule may use: a call's head as the proxy saw
  it when it ended, without its host (the system says it), its body, or
  its client's groups and scopes.
  """
  @spec condition_types() :: [String.t()]
  def condition_types, do: @condition_types

  postgres do
    table "alert_own_rules"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :system, on_delete: :delete
    end
  end

  json_api do
    type "own_alert_rule"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/own-alert-rules"
      index :api_read
      get :read
    end
  end

  actions do
    defaults [:read, :destroy]

    read :api_read do
      description "The tenant's own alert rules."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [name: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    create :create do
      primary? true
      accept @fields ++ [:created_by]
      change &on_its_system/2
      validate Alternera.Alerts.OwnRule.Validate
      validate Alternera.Accounts.Validations.EnvironmentInTenant
    end

    create :import do
      description "Recreate an own rule from an export, with its id."
      accept [:id | @fields]
      validate Alternera.Alerts.OwnRule.Validate
      validate Alternera.Accounts.Validations.EnvironmentInTenant
    end

    create :from_draft do
      description "A rule a request's draft added, live under the id it had there."
      accept [:id, :created_by | @fields]
      change &on_its_system/2
      validate Alternera.Alerts.OwnRule.Validate
      validate Alternera.Accounts.Validations.EnvironmentInTenant
    end

    update :update do
      primary? true
      require_atomic? false
      accept @fields
      change &on_its_system/2
      validate Alternera.Alerts.OwnRule.Validate
      validate Alternera.Accounts.Validations.EnvironmentInTenant
    end
  end

  # A rule given a system with the scope left at all traffic is on that
  # system: "all traffic" names no system, so it can mean nothing else.
  @doc false
  def on_its_system(changeset, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :system_id) and
         Ash.Changeset.get_attribute(changeset, :scope) == :all and
         not is_nil(Ash.Changeset.get_attribute(changeset, :system_id)),
       do: Ash.Changeset.force_change_attribute(changeset, :scope, :system),
       else: changeset
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: @members}
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type([:create, :update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    # Writable so an import keeps a rule's id (`:import`).
    uuid_v7_primary_key :id, writable?: true

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200, min_length: 1
    end

    attribute :scope, :atom do
      allow_nil? false
      public? true
      default :all
      constraints one_of: [:all, :system, :host, :api, :client, :pipeline]

      description "What the calls go to or come from: all traffic, a system, an unnamed host, an API, a client or a pipeline."
    end

    # A plain id, not a `belongs_to`: `Testing.Environment` sits in a
    # boundary above this one. The foreign key (on delete cascade: a rule
    # watches nothing once its environment is gone) is in the migration;
    # `EnvironmentInTenant` keeps it to the rule's tenant.
    attribute :environment_id, :uuid do
      allow_nil? true
      public? true

      description "The environment whose traffic the rule watches; nil for Live, the requests that run in no environment."
    end

    attribute :made_by, :uuid do
      public? true

      description "Only the calls this pipeline made (its id); nil for calls made by any. Not with the scope pipeline."
    end

    attribute :ref, :string do
      public? true
      constraints max_length: 300

      description "The host, or the API's, client's or pipeline's id; nil for all traffic and a system."
    end

    attribute :ref_name, :string do
      public? true
      constraints max_length: 300
      description "What the host, API, client or pipeline was called when picked."
    end

    attribute :conditions, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description "Match conditions (`Alternera.Matching`) every counted call must meet; none for every call."
    end

    attribute :compare, :atom do
      allow_nil? false
      public? true
      default :more
      constraints one_of: [:more, :fewer]
    end

    attribute :amount, :integer do
      allow_nil? false
      public? true
      default 1
      constraints min: 0, max: 1_000_000
    end

    attribute :unit, :atom do
      allow_nil? false
      public? true
      default :calls
      constraints one_of: [:calls, :percent]
    end

    attribute :answer, :atom do
      allow_nil? false
      public? true
      default :any
      constraints one_of: [:status, :"4xx", :"5xx", :refused, :slower, :any]
    end

    attribute :status, :integer do
      public? true
      constraints min: 100, max: 599
    end

    attribute :slower_ms, :integer do
      public? true
      constraints min: 1, max: 600_000
    end

    attribute :window, :integer do
      allow_nil? false
      public? true
      default 10
      constraints min: 1, max: 60
    end

    attribute :over_after, :integer do
      allow_nil? false
      public? true
      default 30
      constraints min: 1, max: 1440
    end

    attribute :text, :string do
      public? true
      constraints max_length: 300
    end

    attribute :enabled, :boolean do
      allow_nil? false
      public? true
      default true
    end

    attribute :tell, :map do
      allow_nil? false
      public? true
      default %{}
    end

    attribute :urgency, :atom do
      allow_nil? false
      public? true
      default :normal
      constraints one_of: [:low, :normal, :high]
    end

    attribute :quiet_from, :string do
      public? true
      constraints match: ~r/^([01][0-9]|2[0-3]):[0-5][0-9]$/
    end

    attribute :quiet_to, :string do
      public? true
      constraints match: ~r/^([01][0-9]|2[0-3]):[0-5][0-9]$/
    end

    attribute :created_by, :string do
      public? true
      constraints max_length: 200
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :system, Alternera.Landscape.ExternalSystem do
      public? true
      description "The system whose calls it counts; nil for every system."
    end
  end
end
