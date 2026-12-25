defmodule Alternera.Pipelines.Recipe do
  @moduledoc """
  A tenant's own pipeline recipe: a whole pipeline (`pipeline_text`, in
  the text `get_pipeline_text` writes) and the tests that prove it
  (`tests_text`), with a title, a one-line description, a category and
  labels the recipe search scores, as the guide's shipped recipes have.

  A recipe is only kept with a test that passes on it. The check runs the
  texts as `check_pipeline_text` would, which lives in the MCP layer this
  domain may not call, so the check is not run here:
  `Alternera.Mcp.RecipeCheck` runs it and then this resource's
  action, telling the action so through the private argument `checked`
  (and `stale_reason` for an import that failed it, which is kept stale
  rather than refused). A create, or an update that changes either text,
  without `checked` is refused, so no caller can skip the check by
  calling the action alone. What needs no run is checked here: the caps,
  the slug, and that no test holds a masked value (`MaskToken`), which
  would make the recipe a copy of one tenant's secret.

  `stale` recipes are kept but leave the search: the staleness worker
  (`Workers.RecipeStalenessChecker`) re-runs the check nightly and writes
  its outcome through `:record_check`, which keeps no version.

  Every member reads the recipes; tenant admins and developers write them, the
  assistant's conversation key of one included (the sidebar asks before
  the tool runs). At most #{200} recipes a tenant. A write drops the
  tenant's cached recipes (`Recipes.refresh/1`) after its transaction, and
  every change is kept as a version (`Recipe.Version`, with who made it).
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource, AshPaperTrail.Resource]

  require Logger
  require Ash.Query

  alias Alternera.MaskToken
  alias Alternera.Pipelines.RecipeIndex
  alias Alternera.Pipelines.Recipes

  @max_per_tenant 200
  @max_pipeline_bytes 4_096
  @max_tests_bytes 2_048

  @categories [:headers, :body, :routing, :answering, :auth, :caching, :testing, :other]

  @fields [
    :title,
    :slug,
    :description,
    :category,
    :labels,
    :pipeline_text,
    :tests_text,
    :source_pipeline_id
  ]

  @doc "The most recipes a tenant may have."
  @spec max_per_tenant() :: pos_integer()
  def max_per_tenant, do: @max_per_tenant

  @doc "The categories a recipe may have, in the order the UI offers them."
  @spec categories() :: [atom()]
  def categories, do: @categories

  @doc "The most bytes of a recipe's pipeline text."
  @spec max_pipeline_bytes() :: pos_integer()
  def max_pipeline_bytes, do: @max_pipeline_bytes

  @doc "The most bytes of a recipe's tests text."
  @spec max_tests_bytes() :: pos_integer()
  def max_tests_bytes, do: @max_tests_bytes

  postgres do
    table "pipeline_recipes"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
    end

    custom_indexes do
      index [:tenant_id]
    end
  end

  json_api do
    type "recipe"

    # The reads; what changes one is in the MCP tools' module, which has a
    # route per operation (`Alternera.Mcp.ApiRoutes`).
    routes do
      base "/tenants/:tenant_id/recipes"
      index :api_read
      get :read
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)
    create_version_on_destroy?(true)
    ignore_actions([:record_check])

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, Alternera.Accounts.User,
      domain: Alternera.Accounts,
      allow_nil?: true
    )

    ignore_attributes([:inserted_at, :updated_at, :checked_at])
  end

  code_interface do
    define :list_recipes, action: :read
    define :get_recipe, action: :read, get_by: [:id]
    define :delete_recipe, action: :destroy
  end

  actions do
    defaults [:read]

    read :api_read do
      description "The tenant's own recipes."

      argument :updated_since, :utc_datetime_usec do
        description "Only the ones changed at or after this time"
      end

      prepare build(sort: [title: :asc, id: :asc])
      prepare {Alternera.Preparations.UpdatedSince, field: :updated_at}
      pagination offset?: true, countable: true, default_limit: 100, max_page_size: 1000
    end

    # Run by `Mcp.RecipeCheck.create/3` and `import/3`, which check the
    # texts first and say so in `checked`.
    create :create do
      primary? true
      accept [:tenant_id | @fields]

      argument :checked, :boolean, public?: false, default: false
      argument :stale_reason, :string, public?: false, allow_nil?: true

      change &__MODULE__.derive_slug/2
      validate &__MODULE__.validate_checked/2
      validate &__MODULE__.validate_texts/2
      validate &__MODULE__.validate_labels/2
      validate &__MODULE__.validate_room/2
      change &__MODULE__.record_outcome/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    # Run by `Mcp.RecipeCheck.update/3` and `import_replace/3`.
    update :update do
      primary? true
      accept @fields
      require_atomic? false

      argument :checked, :boolean, public?: false, default: false
      argument :stale_reason, :string, public?: false, allow_nil?: true

      change &__MODULE__.derive_slug/2
      validate &__MODULE__.validate_checked/2
      validate &__MODULE__.validate_texts/2
      validate &__MODULE__.validate_labels/2
      change &__MODULE__.record_outcome/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    # The staleness worker's outcome of a check; keeps no version.
    update :record_check do
      accept [:stale, :stale_reason, :checked_at]
      require_atomic? false

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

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

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 80, trim?: true, allow_empty?: false
      description "What the recipe does, in a few words; the slug is made from it."
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
      constraints max_length: 100, match: ~r/\A[a-z0-9_]+\z/

      description "The recipe's name in the search and the guide (topic recipe:tenant/<slug>): the title's words, lowercase, joined by underscores."
    end

    attribute :description, :string do
      allow_nil? false
      public? true
      constraints max_length: 200, trim?: true, allow_empty?: false
      description "One line on when to use the recipe."
    end

    attribute :category, :atom do
      allow_nil? false
      default :other
      public? true
      # `@categories`, written out for the constraint.
      constraints one_of: [
                    :headers,
                    :body,
                    :routing,
                    :answering,
                    :auth,
                    :caching,
                    :testing,
                    :other
                  ]
    end

    attribute :labels, :map do
      allow_nil? false
      default %{}
      public? true
      description "Words the search scores, as key=value pairs (plugin=set, side=before)."
    end

    attribute :pipeline_text, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false
      description "The pipeline, in the text get_pipeline_text writes; at most #{4_096} bytes."
    end

    attribute :tests_text, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false

      description "The tests that prove it, as check_pipeline_text takes them; at most #{2_048} bytes."
    end

    attribute :source_pipeline_id, :uuid do
      allow_nil? true
      public? true
      description "The pipeline the recipe was saved from, if any; not a reference."
    end

    attribute :stale, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether its test failed at the last check; a stale recipe leaves the search."
    end

    attribute :stale_reason, :string do
      allow_nil? true
      public? true
      description "What failed, when stale."
    end

    attribute :checked_at, :utc_datetime_usec do
      allow_nil? true
      public? true
      description "When the check last ran."
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_slug, [:tenant_id, :slug],
      field_names: [:title],
      message: "the tenant has a recipe with this title already (its slug is taken)"
  end

  @doc false
  # The slug from the title when none is given: on a create, and on an
  # update that changes the title.
  def derive_slug(changeset, _context) do
    title = Ash.Changeset.get_attribute(changeset, :title)

    derive? =
      is_binary(title) and not Ash.Changeset.changing_attribute?(changeset, :slug) and
        (changeset.action_type == :create or Ash.Changeset.changing_attribute?(changeset, :title))

    if derive?,
      do: Ash.Changeset.force_change_attribute(changeset, :slug, RecipeIndex.slug(title)),
      else: changeset
  end

  @doc false
  def validate_checked(changeset, _context) do
    texts_change? =
      changeset.action_type == :create or
        Ash.Changeset.changing_attribute?(changeset, :pipeline_text) or
        Ash.Changeset.changing_attribute?(changeset, :tests_text)

    if texts_change? and Ash.Changeset.get_argument(changeset, :checked) != true do
      {:error,
       field: :pipeline_text,
       message:
         "a recipe's texts are saved through Alternera.Mcp.RecipeCheck, which checks them first"}
    else
      :ok
    end
  end

  @doc false
  def validate_texts(changeset, _context) do
    pipeline = Ash.Changeset.get_attribute(changeset, :pipeline_text)
    tests = Ash.Changeset.get_attribute(changeset, :tests_text)

    with :ok <- bytes(:pipeline_text, "pipeline text", pipeline, @max_pipeline_bytes),
         :ok <- bytes(:tests_text, "tests text", tests, @max_tests_bytes) do
      case masked_value_error(tests) do
        nil -> :ok
        message -> {:error, field: :tests_text, message: message}
      end
    end
  end

  defp bytes(field, what, text, max) when is_binary(text) and byte_size(text) > max,
    do:
      {:error,
       field: field,
       message: "the #{what} is #{byte_size(text)} bytes; a recipe's is at most #{max} bytes"}

  defp bytes(_field, _what, _text, _max), do: :ok

  @doc """
  The refusal of a tests text that holds a masked value (`MaskToken`),
  naming the test it is in when the text says; nil when it holds none.
  """
  @spec masked_value_error(String.t() | nil) :: String.t() | nil
  def masked_value_error(tests) when is_binary(tests) do
    tests
    |> String.split("\n")
    |> Enum.reduce_while(nil, fn line, name ->
      cond do
        MaskToken.token?(line) -> {:halt, {:found, name}}
        test_name = test_name(line) -> {:cont, test_name}
        true -> {:cont, name}
      end
    end)
    |> case do
      {:found, nil} -> "a recipe's test cannot hold a masked value"
      {:found, name} -> "a recipe's test cannot hold a masked value (test #{inspect(name)})"
      _none -> nil
    end
  end

  def masked_value_error(_tests), do: nil

  defp test_name(line) do
    case Regex.run(~r/^\s*-\s*name:\s*(.+?)\s*$/, line, capture: :all_but_first) do
      [name] -> String.trim(name, "\"")
      nil -> nil
    end
  end

  @doc false
  def validate_labels(changeset, _context) do
    labels = Ash.Changeset.get_attribute(changeset, :labels) || %{}

    if Enum.all?(labels, fn {key, value} -> label_text?(key) and is_binary(value) end),
      do: :ok,
      else:
        {:error,
         field: :labels, message: "a label is a name and a value, both text (side: before)"}
  end

  defp label_text?(key), do: is_binary(key) or (is_atom(key) and not is_nil(key))

  @doc false
  def validate_room(changeset, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    __MODULE__
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count(actor: Alternera.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, count} when count >= @max_per_tenant ->
        {:error, field: :title, message: "a tenant has at most #{@max_per_tenant} recipes"}

      {:ok, _count} ->
        :ok

      {:error, error} ->
        Logger.error("Could not count the recipes of tenant #{tenant_id}: #{inspect(error)}")
        {:error, field: :title, message: "the tenant's recipes could not be counted"}
    end
  end

  @doc false
  # A save the check ran for records its outcome: checked now, and stale
  # with the reason only for an import that failed it.
  def record_outcome(changeset, _context) do
    if Ash.Changeset.get_argument(changeset, :checked) == true do
      reason = Ash.Changeset.get_argument(changeset, :stale_reason)

      Ash.Changeset.force_change_attributes(changeset,
        checked_at: DateTime.utc_now(),
        stale: not is_nil(reason),
        stale_reason: reason
      )
    else
      changeset
    end
  end

  @doc false
  def refresh_cache(_changeset, {:ok, record}, _context) do
    Recipes.refresh(record.tenant_id)
    {:ok, record}
  end

  def refresh_cache(_changeset, {:error, error}, _context), do: {:error, error}
end
