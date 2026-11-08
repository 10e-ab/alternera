defmodule AlterneraProxy.Assistant.ContextSwitch do
  @moduledoc """
  One item a tenant turned off in what the assistant gives a model to
  read: one row per item per tenant, read and written through
  `AlterneraProxy.Assistant.ContextOverrides` (`disable/3`, `enable/3`).

    * `item` — the item's key (`ContextSwitch.Item`): `area:<area>`,
      `guide:<topic>`, `conventions`, `tool:<name>` or `recipe:<slug>`.

  No row means on; turning an item back on deletes the row. A turned-off
  tool leaves the tenant's MCP tool list for every client and its calls
  are refused, as a tool's edited description reaches every client; a
  topic, the conventions line and a recipe are no longer served by
  `get_pipeline_guide` and the notes; an area no longer adds its tools to
  the assistant's compact tool list. Tenant admins write the rows; every
  member reads them; the assistant's conversation key may read and never
  write (`Validations.NotByAssistant` with `fields: :all`). A write drops
  the tenant's cached overrides and switches (`ContextOverrides.refresh/1`)
  after its transaction.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Assistant.ContextOverrides
  alias AlterneraProxy.Assistant.ContextSwitch.Item

  # The key's pattern has a module of its own, so that this resource and
  # `ContextOverrides` (which calls it at run time) never compile against
  # each other.
  @item Item.pattern()

  postgres do
    table "assistant_context_switches"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :disable
    define :enable, action: :destroy
    define :list, action: :read
  end

  actions do
    defaults [:read]

    create :disable do
      description "Turns an item off for the tenant; turning it off twice keeps one row."
      upsert? true
      upsert_identity :unique_item
      upsert_fields [:updated_at]

      accept [:tenant_id, :item]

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

    # What the model is given is the tenant's to decide: a tenant admin's,
    # and a key acting for one needs that role too.
    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    policy action_type(:destroy) do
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

    attribute :item, :string do
      allow_nil? false
      public? true
      constraints match: @item

      description "The item turned off: area:<area>, guide:<topic>, conventions, tool:<name> or recipe:<slug>."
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
    identity :unique_item, [:tenant_id, :item]
  end
end
