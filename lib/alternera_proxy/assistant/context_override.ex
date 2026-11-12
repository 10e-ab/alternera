defmodule AlterneraProxy.Assistant.ContextOverride do
  @moduledoc """
  A tenant's own text for one part of what the assistant gives a model to
  read, in place of the shipped text: one row per overridden part per
  tenant, read and written through `AlterneraProxy.Assistant.ContextOverrides`.

    * `part` — the part's key: `system_prompt`, `guide:core`,
      `guide:<topic>` (a guide topic, a plugin's id or `large-bodies`) or
      `tool:<name>` (an MCP tool's description, which every client of the
      tenant sees).
    * `text` — the tenant's text, at most the part's budget
      (`ContextOverrides.max_bytes/1`, from `Assistant.ContextBudget`): an
      override counts against the same budget as the part it replaces.
    * `shipped_hash` — the SHA-256 of the shipped text the override was
      written against (`ContextOverrides.hash/1`). When a release changes
      the shipped text, the hashes differ and the part is stale: the
      Context page shows the change and the admin restores or keeps
      (`:keep` writes the new hash).

  No row means the shipped text; Restore deletes the row and nothing
  else, so no second copy of a shipped text is ever stored. Tenant admins
  write the rows; every member reads them; the assistant's conversation
  key may read and never write (`Validations.NotByAssistant` with
  `fields: :all` on every write action), since what the model is told is
  the tenant's to decide. A write drops the tenant's cached overrides
  (`ContextOverrides.refresh/1`) after its transaction.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Assistant.ContextOverride.Part
  alias AlterneraProxy.Assistant.ContextOverrides

  # The key's pattern has a module of its own, so that this resource and
  # `ContextOverrides` (which calls it at run time) never compile against
  # each other.
  @part Part.pattern()

  postgres do
    table "assistant_context_overrides"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :put
    define :keep
    define :restore, action: :destroy
    define :list, action: :read
  end

  actions do
    defaults [:read]

    create :put do
      description "Writes a tenant's text for a part, over the stored one if any."
      upsert? true
      upsert_identity :unique_part
      upsert_fields [:text, :shipped_hash]

      accept [:tenant_id, :part, :text, :shipped_hash]

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

      validate &__MODULE__.validate_size/2

      change after_transaction(&__MODULE__.refresh_cache/3)
    end

    update :keep do
      description "Keeps the tenant's text after the shipped text changed: records the new shipped hash."
      accept [:shipped_hash]
      require_atomic? false

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: :all, message: "the assistant may not change what it is told"}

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
  def validate_size(changeset, _context) do
    part = Ash.Changeset.get_attribute(changeset, :part)
    text = Ash.Changeset.get_attribute(changeset, :text)
    tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

    # A plugin's topic shares its budget with the tenant's note for it.
    with true <- is_binary(part) and is_binary(text),
         max when is_integer(max) <- ContextOverrides.max_bytes(part, tenant_id),
         true <- byte_size(text) > max do
      {:error,
       field: :text,
       message:
         "is #{byte_size(text)} bytes; this part's budget is #{max} bytes " <>
           "(#{byte_size(text) - max} over)"}
    else
      _within -> :ok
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

    attribute :part, :string do
      allow_nil? false
      public? true
      constraints match: @part

      description "The part the text replaces: system_prompt, guide:core, guide:<topic> or tool:<name>."
    end

    attribute :text, :string do
      allow_nil? false
      public? true
      constraints trim?: false, allow_empty?: false
      description "The tenant's text for the part, at most the part's budget in bytes."
    end

    attribute :shipped_hash, :string do
      allow_nil? false
      public? true
      constraints match: ~r/\A[0-9a-f]{64}\z/
      description "The SHA-256 (hex) of the shipped text the override was written against."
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
    identity :unique_part, [:tenant_id, :part]
  end
end
