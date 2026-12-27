defmodule Alternera.Pipelines.MigrationSite do
  @moduledoc """
  A migration (`Pipelines.MigrationUnit`) in one environment: the reverse site
  its requests come in through there, whose `environment_id` says which
  environment that is, and

    * `answers`: `:old`, the other platform, or `:new`, the unit's pipeline;
    * `compare`: whether the pipeline is compared with the other platform on
      the requests recorded there (`Testing.MigrationComparison`). Where the
      pipeline answers, the other platform is asked too, which takes requests
      that only read and a platform behind the site (`asks?/2`);
    * `done`: a person's mark that the other platform is no longer needed
      there, which ends comparing. Only where the pipeline answers, and gone
      when the other platform is made to answer again.

  While `answers` is `:old` the pipeline is held in the environment
  (`MigrationUnit.holds/1`). Making it answer asks that it would run there
  (`Validations.MigrationAnswer`): enabled, and in the environment's release
  where it takes releases.

  A unit has one site for each environment, so a site in a migration keeps its
  environment, and is not deleted (`Validations.SiteInMigration`).

  `compared_at`, `compared_ids` and `not_compared_ids` are the last
  comparison's requests that came in here.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Licensing
  alias Alternera.Pipelines.Changes
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Pipelines.Validations
  alias Alternera.Repo
  alias Ecto.Adapters.SQL

  postgres do
    table "migration_sites"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :unit, on_delete: :delete
      reference :reverse_site, on_delete: :delete
    end
  end

  actions do
    defaults [:read]

    # Written with its unit, whose action asks who may
    # (`Changes.ManageMigrationSites`).
    create :add do
      accept [:unit_id, :reverse_site_id]
    end

    destroy :remove do
      require_atomic? false
    end

    update :answer do
      accept [:answers]
      require_atomic? false
      validate Validations.MigrationAnswer

      # Comparing goes on where the other platform can still be asked, and what
      # it answers is not done.
      change fn changeset, _context ->
        cond do
          Ash.Changeset.get_attribute(changeset, :answers) == :old ->
            Ash.Changeset.force_change_attribute(changeset, :done, false)

          asked_after_switch?(changeset.data) ->
            changeset

          true ->
            Ash.Changeset.force_change_attribute(changeset, :compare, false)
        end
      end

      change Changes.HoldMigrationPipeline
    end

    update :compare do
      accept [:compare]
      require_atomic? false
      validate Validations.MigrationAnswer
    end

    update :finish do
      accept [:done]
      require_atomic? false
      validate Validations.MigrationAnswer

      change fn changeset, _context ->
        if Ash.Changeset.get_attribute(changeset, :done),
          do: Ash.Changeset.force_change_attribute(changeset, :compare, false),
          else: changeset
      end
    end

    update :compared do
      accept [:compared_at, :compared_ids, :not_compared_ids]
    end

    # With its unit, which got another pipeline (`Changes.RestartMigration`).
    update :restart do
      accept []
      change set_attribute(:answers, :old)
      change set_attribute(:compare, false)
      change set_attribute(:done, false)
      change set_attribute(:compared_at, nil)
      change set_attribute(:compared_ids, [])
      change set_attribute(:not_compared_ids, [])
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

    policy action([:add, :remove, :compared, :restart]) do
      forbid_if always()
    end

    # Who may save a pipeline decides whether clients reach it.
    policy action([:answer, :compare, :finish]) do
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

    attribute :answers, :atom do
      allow_nil? false
      default :old
      public? true
      constraints one_of: [:old, :new]
      description "Who answers its requests here: old, the other platform, or new, the pipeline."
    end

    attribute :compare, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the pipeline is compared with the other platform here."
    end

    attribute :done, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether the other platform is no longer needed here."
    end

    attribute :compared_at, :utc_datetime_usec, public?: true

    attribute :compared_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true
      description "The requests the last comparison took here."
    end

    attribute :not_compared_ids, {:array, :uuid} do
      allow_nil? false
      default []
      public? true
      description "Those of them that could not be compared."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :unit, MigrationUnit do
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :reverse_site, Alternera.Proxy.ReverseSite do
      domain Alternera.Proxy
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :unique_site, [:unit_id, :reverse_site_id]
  end

  @doc """
  Whether the other platform can be asked where the pipeline answers
  (`Testing.OldPlatform`): `:ok`, or `:writes` when no request of `unit` only
  reads, `:no_upstream` when `reverse_site` has no platform behind it, or
  `:sign_in` when it takes no request without a sign-in: what a client signs in
  with is not recorded, so a copy has none.
  """
  @spec asks?(MigrationUnit.t(), map()) :: :ok | :writes | :no_upstream | :sign_in
  def asks?(unit, reverse_site) do
    cond do
      not MigrationUnit.reads?(unit) -> :writes
      reverse_site.upstream_host in [nil, ""] -> :no_upstream
      reverse_site.sign_in == :required -> :sign_in
      true -> :ok
    end
  end

  defp asked_after_switch?(site) do
    case Ash.load(site, [:unit, :reverse_site], tenant: site.tenant_id, authorize?: false) do
      {:ok, %{unit: unit, reverse_site: reverse_site}} ->
        asks?(unit, reverse_site) == :ok

      {:error, error} ->
        Logger.error("Migration site #{site.id} was not read: #{inspect(error)}")
        false
    end
  end

  @typedoc "An environment as a migration shows it."
  @type environment :: %{id: String.t(), name: String.t(), color: String.t() | nil}

  @doc """
  The tenant's environments that a site's requests can run in, by id:
  `{:ok, environments}` or `:error` (logged). As the door resolves them
  (`Proxy.RequestEnvironment`), a named one counts only with the
  `environments` licence, or built in: a site in another runs in Live.
  """
  @spec environments(String.t()) :: {:ok, %{String.t() => environment()}} | :error
  def environments(tenant_id) do
    case SQL.query(
           Repo,
           "SELECT id::text, name, color FROM environments WHERE tenant_id = $1 AND (builtin OR $2)",
           [Ecto.UUID.dump!(tenant_id), Licensing.feature_enabled?(:environments)]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok,
         Map.new(rows, fn [id, name, color] -> {id, %{id: id, name: name, color: color}} end)}

      {:error, error} ->
        Logger.error("The environments of tenant #{tenant_id} were not read: #{inspect(error)}")
        :error
    end
  end

  @doc "The one of `environments/1` that `reverse_site`'s requests run in, nil for Live."
  @spec environment(map(), %{String.t() => environment()}) :: environment() | nil
  def environment(%{environment_id: id}, environments), do: environments[to_string(id)]
end
