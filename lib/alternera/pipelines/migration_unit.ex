defmodule Alternera.Pipelines.MigrationUnit do
  @moduledoc """
  One integration being moved here from another platform: which requests belong
  to it (`conditions`, as a pipeline's), the pipeline that is to take over,
  once there is one, and for each environment the reverse site they come in
  through (`Pipelines.MigrationSite`), with who answers there.

  Where the other platform answers, the pipeline is **held** (`holds/1`): it is
  left out of what the environment runs, so no client reaches it however it is
  saved, enabled or released. In Live, the default environment, it is held until
  it is made to answer there, whether the unit has a site there or not. A named
  environment without a site of the unit runs it as before, which is one way to
  try it.

  A pipeline let go while it is enabled and held would answer clients from the
  next request, so the unit is not deleted, nor given another pipeline, before
  the one it holds is switched off (`Validations.MigrationPipeline`). With another
  pipeline it starts over (`Changes.RestartMigration`).

  It belongs to a request (`Intakes.Intake`), or straight to a spec
  (`Specs.Spec`), or to neither.

  `compared_at` is when it was last compared (`Testing.MigrationComparison`).
  What that found is `Testing.MigrationFinding`.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.Changes
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.Validations

  postgres do
    table "migration_units"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :pipeline, on_delete: :nilify
      reference :request, on_delete: :nilify
      reference :spec, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:name, :conditions, :pipeline_id, :request_id, :spec_id]
      argument :site_ids, {:array, :uuid}, allow_nil?: false
      validate Validations.MigrationPipeline
      validate Validations.MigrationBelongsTo
      change Changes.ValidateConditions
      change Changes.ManageMigrationSites
      change Changes.HoldMigrationPipeline
    end

    update :update do
      primary? true
      accept [:name, :conditions, :pipeline_id, :request_id, :spec_id]
      argument :site_ids, {:array, :uuid}
      require_atomic? false
      validate Validations.MigrationPipeline
      validate Validations.MigrationBelongsTo
      change Changes.ValidateConditions
      change Changes.ManageMigrationSites
      change Changes.RestartMigration
      change Changes.HoldMigrationPipeline
    end

    update :compared do
      accept [:compared_at]
    end

    destroy :destroy do
      primary? true
      require_atomic? false
      validate Validations.MigrationPipeline
      change Changes.HoldMigrationPipeline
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
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # Who may save a pipeline decides whether clients reach it.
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

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: 200
      description "The integration, as people call it."
    end

    attribute :conditions, {:array, :map} do
      allow_nil? false
      default []
      public? true

      description "Which of the site's requests belong to it, as a pipeline's conditions. None: all of them."
    end

    attribute :compared_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :request, Alternera.Intakes.Intake do
      domain Alternera.Intakes
      public? true
      attribute_writable? true
      description "The request it is done for. The spec is then the request's."
    end

    belongs_to :spec, Alternera.Specs.Spec do
      domain Alternera.Specs
      public? true
      attribute_writable? true
      description "The spec it carries out, when no request asked for it."
    end

    has_many :sites, MigrationSite do
      destination_attribute :unit_id
      public? true
    end

    belongs_to :pipeline, Alternera.Pipelines.Pipeline do
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_name, [:name] do
      message "a migration with this name exists already"
    end

    identity :unique_pipeline, [:pipeline_id] do
      message "another migration has this pipeline"
    end
  end

  @doc """
  Whether some of the unit's requests only read: none can when its conditions
  ask for other methods than `GET` and `HEAD`.
  """
  @spec reads?(t()) :: boolean()
  def reads?(%{conditions: conditions}) do
    Enum.all?(conditions, fn
      %{"type" => "method", "value" => value} = condition ->
        named = value |> List.wrap() |> Enum.map(&(&1 |> to_string() |> String.upcase()))

        if condition["negate"] in [true, "true"],
          do: Enum.any?(~w(GET HEAD), &(&1 not in named)),
          else: Enum.any?(~w(GET HEAD), &(&1 in named))

      _condition ->
        true
    end)
  end

  @typedoc """
  What a tenant's units hold: by pipeline id, who answers in each environment
  that a unit has a site in (nil: Live).
  """
  @type holds :: %{String.t() => %{(String.t() | nil) => :old | :new}}

  @doc "`{:ok, holds}` of the tenant's units that have a pipeline, or `:error` (logged)."
  @spec holds(String.t()) :: {:ok, holds()} | :error
  def holds(tenant_id) do
    __MODULE__
    |> Ash.Query.filter(not is_nil(pipeline_id))
    |> Ash.Query.select([:pipeline_id])
    |> Ash.Query.load(sites: [:reverse_site])
    |> Ash.read(tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, []} ->
        {:ok, %{}}

      {:ok, units} ->
        with {:ok, environments} <- MigrationSite.environments(tenant_id) do
          {:ok, Map.new(units, &{to_string(&1.pipeline_id), answers(&1.sites, environments)})}
        end

      {:error, error} ->
        Logger.error("The migrations of tenant #{tenant_id} were not read: #{inspect(error)}")
        :error
    end
  end

  # Two sites in one environment (the licence ran out): the old one counts.
  defp answers(sites, environments) do
    Enum.reduce(sites, %{}, fn site, acc ->
      environment = MigrationSite.environment(site.reverse_site, environments)

      Map.update(acc, environment && environment.id, site.answers, fn who ->
        if :old in [who, site.answers], do: :old, else: :new
      end)
    end)
  end

  @doc """
  The ids of the pipelines `holds` keeps out of environment `environment_id`
  (nil: Live). With `follows_live?` the environment runs what Live runs, and
  so without what is held there, unless a unit says otherwise for it.
  """
  @spec held(holds(), String.t() | nil, boolean()) :: MapSet.t(String.t())
  def held(holds, environment_id, follows_live? \\ false) do
    for {pipeline_id, answers} <- holds,
        held?(answers, environment_id, follows_live?),
        into: MapSet.new() do
      pipeline_id
    end
  end

  defp held?(answers, nil, _follows_live?), do: Map.get(answers, nil, :old) == :old

  defp held?(answers, environment_id, follows_live?) do
    case answers do
      %{^environment_id => who} -> who == :old
      _none -> follows_live? and held?(answers, nil, false)
    end
  end

  @doc "`pipelines` without those held in the environment (`held/3`), or `:error`."
  @spec without_held([map()], String.t(), String.t() | nil, boolean()) ::
          {:ok, [map()]} | :error
  def without_held(pipelines, tenant_id, environment_id, follows_live? \\ false)
  def without_held([], _tenant_id, _environment_id, _follows_live?), do: {:ok, []}

  def without_held(pipelines, tenant_id, environment_id, follows_live?) do
    with {:ok, holds} <- holds(tenant_id) do
      held = held(holds, environment_id, follows_live?)
      {:ok, Enum.reject(pipelines, &(to_string(&1.id) in held))}
    end
  end
end
