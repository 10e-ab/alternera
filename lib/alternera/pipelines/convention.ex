defmodule Alternera.Pipelines.Convention do
  @moduledoc """
  A tenant's rule for the names and texts its pipelines, tests and
  variables are written with: a pipeline name, a step id, a label, a
  description, a test name or a variable key; or that a new pipeline
  saved through the MCP tools comes with its tests.

  A rule is a check before it is a sentence. `Pipelines.Conventions` applies
  the enabled rules at every write (the editor, the JSON:API, the MCP tools
  and an import): a `:refuse` rule refuses the write with the rule's
  message, a `:warn` rule lets it through with the message among its
  warnings. The same message is the one line `get_pipeline_text` gives a
  model before it writes, so a first try can conform. Nothing of a rule
  enters the assistant's system prompt.

  Kept small on purpose: what a tenant cannot say here is a recipe (a set
  of steps) or advice, not a rule. At most #{50} rules a tenant.

  Tenant admins write the rules; every member reads them. The assistant's
  conversation key may read and never write (`Validations.NotByAssistant`
  with `fields: :all`, on every write action), so a conversation cannot
  talk itself into new rules or out of old ones. A write drops the
  tenant's compiled rules from the settings cache (`Conventions.refresh/1`)
  after its transaction. Every change is kept as a version
  (`Convention.Version`, with who made it).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  require Logger
  require Ash.Query

  alias Alternera.Pipelines.Conventions

  @max_per_tenant 50

  @fields [
    :applies_to,
    :rule_kind,
    :rule,
    :values,
    :label_key,
    :severity,
    :message,
    :example,
    :enabled,
    :position
  ]

  @doc "The most rules a tenant may have."
  @spec max_per_tenant() :: pos_integer()
  def max_per_tenant, do: @max_per_tenant

  postgres do
    table "pipeline_conventions"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id]
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at])
  end

  code_interface do
    define :create_convention, action: :create
    define :update_convention, action: :update
    define :delete_convention, action: :destroy
    define :list_conventions, action: :read
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tenant_id | @fields]

      validate {Alternera.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change the tenant's conventions"}

      validate Alternera.Pipelines.Validations.ConventionRule
      validate &__MODULE__.validate_room/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    update :update do
      primary? true
      accept @fields
      require_atomic? false

      validate {Alternera.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change the tenant's conventions"}

      validate Alternera.Pipelines.Validations.ConventionRule

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      validate {Alternera.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change the tenant's conventions"}

      change after_transaction(&__MODULE__.refresh_cache/3)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Every member reads the rules: they are what a save of theirs is
    # checked against, and what the assistant tells them.
    policy action_type(:read) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}

      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    policy action_type(:create) do
      forbid_if {Alternera.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :developer]}
      authorize_if {Alternera.Checks.ActorTenantMembership, roles: [:tenant_admin, :developer]}
    end

    policy action_type([:update, :destroy]) do
      # A key acts with the lower of its role and its owner's: a
      # log_viewer key of a tenant admin must not pass on the owner's
      # membership (`ApiKeyRole` only fails to authorize, it never forbids).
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

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :applies_to, :atom do
      allow_nil? false
      public? true
      # The list of `Conventions.kinds/0`, written out: read at compile
      # time here, it would make this resource wait for that module.
      constraints one_of: [
                    :pipeline_name,
                    :step_id,
                    :pipeline_label,
                    :pipeline_description,
                    :test_name,
                    :variable_key,
                    :pipeline_needs_test
                  ]

      description "What the rule is about: pipeline_name, step_id, pipeline_label, pipeline_description, test_name, variable_key, or pipeline_needs_test (a new pipeline saved through the MCP tools needs its tests)."
    end

    attribute :rule_kind, :atom do
      allow_nil? false
      default :pattern
      public? true
      constraints one_of: [:pattern, :required, :one_of]

      description "pattern: the regular expression in rule matches the whole value; required: the value is present and not blank; one_of: the value is one of values."
    end

    attribute :rule, :string do
      allow_nil? true
      public? true
      constraints max_length: 200, trim?: false, allow_empty?: true

      description "The regular expression of a pattern rule, matched against the whole value; no backreferences, at most 200 bytes."
    end

    attribute :values, {:array, :string} do
      allow_nil? false
      default []
      public? true
      description "The allowed values of a one_of rule."
    end

    attribute :label_key, :string do
      allow_nil? true
      public? true
      constraints max_length: 100
      description "The label a pipeline_label rule is about."
    end

    attribute :severity, :atom do
      allow_nil? false
      default :refuse
      public? true
      constraints one_of: [:refuse, :warn]

      description "refuse: a write that breaks the rule is refused; warn: it is saved with the message as a warning."
    end

    attribute :message, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "What a refusal or warning says, and the hint a model reads before it writes."
    end

    attribute :example, :string do
      allow_nil? true
      public? true
      constraints max_length: 80
      description "A value that keeps the rule, shown after the message."
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    attribute :position, :integer do
      allow_nil? false
      default 0
      public? true
      description "Order among the tenant's rules, lowest first."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  @doc false
  def validate_room(changeset, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    __MODULE__
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count(actor: Alternera.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, count} when count >= @max_per_tenant ->
        {:error, field: :applies_to, message: "a tenant has at most #{@max_per_tenant} rules"}

      {:ok, _count} ->
        :ok

      {:error, error} ->
        Logger.error("Could not count the conventions of tenant #{tenant_id}: #{inspect(error)}")
        {:error, field: :applies_to, message: "the tenant's rules could not be counted"}
    end
  end

  @doc false
  def refresh_cache(_changeset, {:ok, record}, _context) do
    Conventions.refresh(record.tenant_id)
    {:ok, record}
  end

  def refresh_cache(_changeset, {:error, error}, _context), do: {:error, error}
end
