defmodule Alternera.Testing.Environment do
  @moduledoc """
  A named environment of a tenant, such as Development or Staging, holding
  variables that override the tenant's global ones.

  Environments are kept in an order (`position`, 1 first): a new one goes
  last and `reorder` sets the whole order at once. The order is the one
  every list shows and the one promotion will follow
  (`docs/ENVIRONMENTS_DESIGN.md`).

  `source` says which pipelines its requests run: the release last made
  live in it (`Pipelines.EnvironmentReleases`) or what is saved.

  `git_branch`, `location` and `activate_on_arrival` place it on git
  (`Pipelines.GitConnection`, the tenant's repository): the branch its
  releases travel on, whether it runs here or on another installation, and
  whether a release arriving on the branch is made live at once.

  `settings` replaces or adds to tenant settings for the requests that run
  in the environment: the Configuration step's keys, read by
  `Pipelines.SettingOverrides` on write
  (`Changes.NormalizeEnvironmentSettings`) and applied beneath the
  pipelines' own Configuration steps (`Pipelines.EnvironmentSettings`).

  Creating, changing and reordering need the `environments` licence;
  deleting does not, so a tenant whose licence lapsed can always remove
  one (`Alternera.Accounts.TenantDeletion` counts them as a blocker).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  require Logger

  alias Alternera.Pipelines.EnvironmentSettings
  alias Alternera.Pipelines.Git
  alias Alternera.Pipelines.Store
  alias Alternera.Pipelines.Triggers
  alias Alternera.Proxy.RequestEnvironment

  postgres do
    table "environments"
    repo Alternera.Repo
  end

  json_api do
    type "environment"

    routes do
      base "/tenants/:tenant_id/environments"
      get :read
      post :create
      patch :update
      delete :destroy
      index :api_read
      route :post, "/reorder", :reorder
    end

    default_fields [
      :id,
      :name,
      :description,
      :color,
      :position,
      :source,
      :settings,
      :git_branch,
      :location,
      :activate_on_arrival,
      :tenant_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain Alternera.Testing
    define :by_tenant, args: [:tenant_id]
    define :reorder, args: [:ids]
  end

  actions do
    defaults [:read]

    destroy :destroy do
      primary? true
      require_atomic? false

      # The database cascades the environment's variables away; the cached
      # copies in the substitutor would otherwise keep resolving.
      change Alternera.Testing.Changes.InvalidateVariableCache

      # The foreign keys clear `environment_id` on the proxy users and sites
      # that named it; their cached copies would otherwise keep stamping it.
      # Its stores go too (`Store.drop_environment/2`), and its place in
      # the triggers and their states (`Triggers.forget_environment/2`): no
      # foreign key reaches the persistent store's rows, a trigger's list
      # of environments or a trigger state's environment.
      change fn changeset, _context ->
        Ash.Changeset.after_transaction(changeset, fn
          _changeset, {:ok, environment} = result ->
            RequestEnvironment.clear()
            EnvironmentSettings.forget(environment.id)
            __MODULE__.clean_up(environment)
            result

          _changeset, result ->
            result
        end)
      end
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :name,
        :description,
        :color,
        :source,
        :settings,
        :git_branch,
        :location,
        :activate_on_arrival
      ]

      change Alternera.Testing.Changes.NormalizeEnvironmentSettings
      validate &__MODULE__.validate_git/2

      # Extract tenant_id from route params for API requests
      change Alternera.Pipelines.Changes.SetTenantFromRoute

      # Set tenant_id from context if not provided
      change fn changeset, context ->
        if Ash.Changeset.get_attribute(changeset, :tenant_id) do
          changeset
        else
          tenant_id =
            context.tenant || (context.actor && Map.get(context.actor, :current_tenant_id))

          if tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
          else
            changeset
          end
        end
      end

      # A new environment goes last.
      change Alternera.Testing.Changes.AppendEnvironmentPosition
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :name,
        :description,
        :color,
        :source,
        :settings,
        :git_branch,
        :location,
        :activate_on_arrival
      ]

      change Alternera.Testing.Changes.NormalizeEnvironmentSettings
      validate &__MODULE__.validate_git/2

      # This node's cached copy would otherwise keep applying the old
      # settings until its TTL ran out.
      change fn changeset, _context ->
        Ash.Changeset.after_transaction(changeset, fn
          _changeset, {:ok, environment} = result ->
            EnvironmentSettings.forget(environment.id)
            result

          _changeset, result ->
            result
        end)
      end
    end

    action :reorder, {:array, :uuid} do
      description """
      Sets the order of the tenant's environments: `ids` lists every one of
      them, first first. Answers the ids in their new order.
      """

      argument :ids, {:array, :uuid}, allow_nil?: false
      transaction? true

      run Alternera.Testing.Actions.ReorderEnvironments
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [position: :asc, name: :asc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [position: :asc, name: :asc])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # The writes need the `environments` feature and the membership roles
    # `Variable` asks for; reads stay open to every member so the scenario
    # editor can list them.
    #
    # `:destroy` is deliberately EXCLUDED from the gate: deleting an
    # environment moves the tenant toward the free-tier default (no stored
    # environments) and must stay possible after a licence lapse, so a
    # tenant holding one is never permanently stuck on TenantDeletion's
    # `environments` blocker. The tenant_admin/test_admin role requirement
    # for destroy is unchanged — see the `[:update, :destroy]` policy below.
    policy action_type([:create, :update, :action]) do
      forbid_unless {Alternera.Policies.FeatureEnabled, feature: :environments}
      authorize_if always()
    end

    # `reorder` writes every environment of the tenant: the roles that
    # create one may set their order.
    policy action(:reorder) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :test_admin]}
    end

    policy action_type(:create) do
      # `ActorTenantMembership` below only ever looks at the real membership
      # row — see Alternera.Testing.Variable for the same fix/rationale.
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and
                         role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Name of the environment (e.g., Development, Staging, Production)"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 500
      description "Optional description of the environment"
    end

    attribute :position, :integer do
      allow_nil? false
      default 1
      public? true
      constraints min: 1
      description "The environment's place in the tenant's order, 1 first"
    end

    attribute :color, :string do
      public? true
      constraints max_length: 7
      description "Optional color code for UI display (e.g., #22C55E)"
    end

    attribute :source, :atom do
      allow_nil? false
      default :releases
      public? true
      constraints one_of: [:releases, :saves]

      description """
      What the requests that run in this environment get: `releases`, the
      release last made live in it (Promote, Activate in it), or what the
      tenant's default environment serves until one is; `saves`, every
      pipeline as saved.
      """
    end

    attribute :settings, :map do
      allow_nil? false
      default %{}
      public? true

      description """
      Overrides of tenant settings for the requests that run in this
      environment, beneath the pipelines' Configuration steps: the
      Configuration step's keys (`retry_policy`, `timeout_ms`,
      `protocol_preference`, `spool_threshold_bytes`, `large_body_recording`,
      `record_exchange`, `record_execution`, `response_decompression`,
      `send_server_timing`, `pipeline_calls_send_traceparent`,
      `redact_headers`, `redact_query_params`, `redact_request_body`,
      `redact_response_body`, `error_detail`) and their values. An absent key
      uses the tenant's setting; the redaction lists add to the tenant's.
      """
    end

    attribute :git_branch, :string do
      public? true
      # Trimmed, and blank is stored as nil: no branch.
      constraints max_length: 200, trim?: true, allow_empty?: false

      description """
      The branch of the tenant's git repository (its git connection) that
      this environment's releases are written to and read from; none keeps
      the environment off git. Unique per tenant.
      """
    end

    attribute :location, :atom do
      allow_nil? false
      default :local
      public? true
      constraints one_of: [:local, :remote]

      description """
      Where the environment runs: `local`, on this installation; `remote`,
      on another one, reached only through its git branch. A remote
      environment takes releases and needs a branch.
      """
    end

    attribute :activate_on_arrival, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether a release that arrives on the environment's branch is made
      live in it at once; otherwise it lands as a ready release, made live
      by hand. Needs a branch.
      """
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    has_many :variables, Alternera.Testing.Variable do
      public? true
      description "Variables belonging to this environment"
      destination_attribute :environment_id
    end
  end

  identities do
    identity :unique_name_per_tenant, [:tenant_id, :name]

    identity :unique_git_branch_per_tenant, [:tenant_id, :git_branch],
      field_names: [:git_branch],
      message: "is the branch of another environment"
  end

  @doc false
  # A branch git accepts, and the combinations only a branch makes sense
  # of: a remote environment is reached through its branch alone, so it
  # needs one and takes releases (saves never leave this installation).
  def validate_git(changeset, _context) do
    branch = Ash.Changeset.get_attribute(changeset, :git_branch)
    location = Ash.Changeset.get_attribute(changeset, :location)

    cond do
      branch && not Git.branch_name?(branch) ->
        {:error,
         field: :git_branch,
         message:
           "is not a branch name git accepts (letters, digits, '.', '_', '-' and '/' " <>
             "between names; no '..', no name starting with '.' or ending in '.lock')"}

      location == :remote and is_nil(branch) ->
        {:error, field: :git_branch, message: "is needed by a remote environment"}

      location == :remote and Ash.Changeset.get_attribute(changeset, :source) == :saves ->
        {:error,
         field: :source,
         message: "of a remote environment is releases: saves stay on this installation"}

      Ash.Changeset.get_attribute(changeset, :activate_on_arrival) == true and is_nil(branch) ->
        {:error, field: :activate_on_arrival, message: "needs a git branch"}

      true ->
        :ok
    end
  end

  @doc false
  # A failure leaves entries no request can reach any more; it is logged.
  def clean_up(environment) do
    # Logged there.
    Triggers.forget_environment(environment.tenant_id, environment.id)

    case Store.drop_environment(environment.tenant_id, environment.id) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Could not drop the stores of deleted environment #{environment.id} " <>
            "(tenant #{environment.tenant_id}): #{inspect(reason)}"
        )
    end
  end
end
