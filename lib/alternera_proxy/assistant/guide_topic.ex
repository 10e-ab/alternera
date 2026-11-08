defmodule AlterneraProxy.Assistant.GuideTopic do
  # Before the moduledoc, which names it.
  @max_per_tenant 50

  @moduledoc """
  A guide topic a tenant adds to what the assistant may read: one row per
  topic, read through `AlterneraProxy.Assistant.MigrationGuides` (for the
  `migration` kind) and served by `get_pipeline_guide`, never sent unasked.

    * `kind` — what the topic is for; `migration` (a guide for a user
      bringing an integration from another platform) is the only kind so
      far, and the mechanism is the same for any later one.
    * `title` — the topic's title; the slug (`slug`, unique in the tenant)
      is made from it as a recipe's is, and the model reads the topic as
      `migrate:tenant/<slug>`.
    * `source_platform` — the platform a migration guide is a migration
      from. A tenant's guide may name a product: the product is its
      subject. The search scores it as high as the title, and a user's
      message naming it adds a line about the guide
      (`MigrationGuides.hint/2`).
    * `text` — the guide, at most `Assistant.ContextBudget`'s
      `migration_guide` bytes, the budget a shipped guide is held to.
    * `enabled` — off, the guide is neither searched nor served; the row
      stays.

  At most #{@max_per_tenant} topics a tenant, a count before the insert (`validate_room/2`
  on a create, `MigrationGuides.import/3` for an import's upserts), not a
  database constraint: two writes at the same moment may both pass it and
  leave the tenant a topic or two over, which only tenant admins can do and
  which refuses that tenant's next new topic. Tenant admins write the rows; every
  member reads them; the assistant's conversation key may read and never
  write (`Validations.NotByAssistant` with `fields: :all`): what the model
  is told is the tenant's to decide. A write drops the tenant's cached
  context (`ContextOverrides.refresh/1`, which holds these rows beside the
  overrides and switches) after its transaction. Inside an import's outer
  transaction that drop comes before the commit, which is harmless: it
  drops and never loads, a reader in between loads what is committed, and
  the import drops it again once it commits.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger
  require Ash.Query

  alias AlterneraProxy.Assistant.ContextBudget
  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Plugin.Recipes

  @doc "The most topics a tenant may add."
  @spec max_per_tenant() :: pos_integer()
  def max_per_tenant, do: @max_per_tenant

  @doc "The most bytes a topic's text may hold: the `migration_guide` budget."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: ContextBudget.get(:migration_guide)

  postgres do
    table "assistant_guide_topics"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :create
    define :put
    define :update
    define :destroy
    define :list, action: :read
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      description "Adds a guide topic to the tenant."
      accept [:tenant_id, :kind, :title, :source_platform, :text, :enabled]

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      change &__MODULE__.derive_slug/2
      validate &__MODULE__.validate_topic/2
      validate &__MODULE__.validate_room/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    create :put do
      description "Writes a topic by its slug, over the tenant's of the same slug if any: an import."
      upsert? true
      upsert_identity :unique_slug
      upsert_fields [:kind, :title, :source_platform, :text, :enabled]
      accept [:tenant_id, :kind, :title, :slug, :source_platform, :text, :enabled]

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      change &__MODULE__.derive_slug/2
      validate &__MODULE__.validate_topic/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    update :update do
      primary? true
      accept [:title, :source_platform, :text, :enabled]
      require_atomic? false

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      change &__MODULE__.derive_slug/2
      validate &__MODULE__.validate_topic/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      change after_transaction(&__MODULE__.refresh_cache/3)
    end
  end

  @doc false
  # The slug from the title: on a create, and on an update that changes
  # the title. An import's `put` names its slug, which it keeps.
  def derive_slug(changeset, _context) do
    title = Ash.Changeset.get_attribute(changeset, :title)

    derive? =
      is_binary(title) and not Ash.Changeset.changing_attribute?(changeset, :slug) and
        (changeset.action_type == :create or Ash.Changeset.changing_attribute?(changeset, :title))

    if derive?,
      do: Ash.Changeset.force_change_attribute(changeset, :slug, slug(title)),
      else: changeset
  end

  @doc """
  A slug from a title, as a recipe's (lowercase, every run of other
  characters an underscore), at most 80 characters.
  """
  @spec slug(String.t()) :: String.t()
  def slug(title) do
    title |> Recipes.slug() |> String.slice(0, 80) |> String.trim("_")
  end

  @doc false
  # The text within the budget, a slug a title could give, and a platform
  # for a migration guide.
  def validate_topic(changeset, _context) do
    text = Ash.Changeset.get_attribute(changeset, :text)
    slug = Ash.Changeset.get_attribute(changeset, :slug)
    kind = Ash.Changeset.get_attribute(changeset, :kind)
    platform = Ash.Changeset.get_attribute(changeset, :source_platform)
    max = max_bytes()

    cond do
      is_binary(text) and byte_size(text) > max ->
        {:error,
         field: :text,
         message:
           "is #{byte_size(text)} bytes; a guide topic's budget is #{max} bytes " <>
             "(#{byte_size(text) - max} over)"}

      slug == "" ->
        {:error, field: :title, message: "needs a letter or a digit"}

      # An import's `put` names its slug: one a title could not give (a
      # hand-edited file) would be a topic no `migrate:` name reaches.
      is_binary(slug) and slug != slug(slug) ->
        {:error,
         field: :slug,
         message:
           "is lowercase letters, digits and single underscores, as a title gives (#{slug(slug)})"}

      kind == :migration and platform in [nil, ""] ->
        {:error,
         field: :source_platform, message: "names the platform the guide is a migration from"}

      true ->
        :ok
    end
  end

  @doc false
  def validate_room(changeset, _context) do
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    __MODULE__
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.count(actor: AlterneraProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, count} when count >= @max_per_tenant ->
        {:error, field: :title, message: "a tenant has at most #{@max_per_tenant} guide topics"}

      {:ok, _count} ->
        :ok

      {:error, error} ->
        Logger.error("Could not count the guide topics of tenant #{tenant_id}: #{inspect(error)}")
        {:error, field: :title, message: "the tenant's guide topics could not be counted"}
    end
  end

  @doc false
  def refresh_cache(_changeset, {:ok, record}, _context) do
    ContextOverrides.refresh(record.tenant_id)
    {:ok, record}
  end

  def refresh_cache(_changeset, {:error, error}, _context), do: {:error, error}

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false
                     )
                   )
    end

    # What the model is told is the tenant's to decide: a tenant admin's,
    # and a key acting for one needs that role too.
    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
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

    attribute :kind, :atom do
      allow_nil? false
      public? true
      default :migration
      constraints one_of: [:migration]

      description "What the topic is for: migration, a guide for an integration from another platform."
    end

    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: 120, trim?: true, allow_empty?: false
      description "The topic's title; its slug is made from it."
    end

    attribute :slug, :string do
      allow_nil? false
      public? true
      constraints max_length: 80, match: ~r/\A[a-z0-9_]+\z/

      description "The topic's name in the guide (topic migrate:tenant/<slug>): the title's words, lowercase, joined by underscores."
    end

    attribute :source_platform, :string do
      public? true
      constraints max_length: 120, trim?: true

      description "The platform a migration guide is a migration from; the search scores it as high as the title."
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false
      description "The guide a model reads, at most the migration_guide budget in bytes."
    end

    attribute :enabled, :boolean do
      allow_nil? false
      public? true
      default true
      description "Off, the topic is neither searched nor served; the row stays."
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      attribute_writable? true
      public? true
    end
  end

  identities do
    identity :unique_slug, [:tenant_id, :slug],
      field_names: [:title],
      message: "the tenant has a guide topic with this title already (its slug is taken)"
  end
end
