defmodule AlterneraProxy.Pipelines.PluginFile do
  @moduledoc """
  A file a user uploaded into a pipeline step, kept for a plugin
  (`AlterneraProxy.Plugin.Provisional.Files`): today the WebAssembly
  module plugin's compiled modules.

  One row per tenant, plugin and content: `digest` is the lower-case hex
  SHA-256 of `bytes`, and the same file uploaded twice keeps its first
  row (who uploaded it first, and when). A step pins a file by its digest
  in its settings, so a pipeline revision pins exactly one file. Rows are
  never changed; a row nothing refers to is removed a day after it was
  stored (`AlterneraProxy.PluginFileCleanup`), and each tenant's files of a
  plugin are held to a quota (`Plugins.PluginHost.plugin_file_put/5`).

  `bytes` is not public: it is read only to run or check the file, by the
  system actor. `meta` is display data the plugin keeps beside the file
  (a module's imports, exports and declared parameters); nothing enforces
  from it.

  Whoever may edit the tenant's pipelines may store a file: the bytes are
  run inside a sandbox with the limits every step has, and reach nothing
  a script cannot (`docs/internals` of the plugin).
  """

  use Ash.Resource,
    domain: AlterneraProxy.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "plugin_files"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :uploaded_by, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]

    create :create do
      primary? true
      accept [:tenant_id, :plugin_id, :digest, :bytes, :size, :meta]

      argument :uploaded_by_id, :uuid, allow_nil?: true
      change set_attribute(:uploaded_by_id, arg(:uploaded_by_id))

      # The same file stored twice keeps its first row.
      upsert? true
      upsert_identity :unique_file
      upsert_fields []
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # As for a pipeline: a super admin may edit any tenant's pipelines, so
    # may store their files (an API key only with the super_admin role).
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:super_admin]}
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end

    # As a pipeline's create: whoever may edit the tenant's pipelines.
    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  validations do
    validate string_length(:plugin_id, min: 1, max: 100)
    validate match(:digest, ~r/\A[0-9a-f]{64}\z/)
    validate numericality(:size, greater_than_or_equal_to: 0)
  end

  # CRITICAL: without this block, `Ash.read(..., tenant: tenant_id)` would
  # silently ignore the tenant argument and return rows from EVERY tenant.
  # Enforced by test/alternera_proxy/multitenancy_invariant_test.exs.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # One read goes without a tenant: a step's settings checked on save,
    # where no tenant is known, find a file by digest alone
    # (`Plugins.PluginFiles`). Every other read names the tenant.
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :plugin_id, :string do
      allow_nil? false
      public? true
      description "The plugin the file is kept for"
    end

    attribute :digest, :string do
      allow_nil? false
      public? true
      description "Lower-case hex SHA-256 of the bytes"
    end

    attribute :bytes, :binary do
      allow_nil? false
      public? false
      description "The file"
    end

    attribute :size, :integer do
      allow_nil? false
      public? true
    end

    attribute :meta, :map do
      default %{}
      public? true
      description "Display data the plugin keeps beside the file"
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      attribute_writable? false
    end

    belongs_to :uploaded_by, AlterneraProxy.Accounts.User do
      attribute_writable? false
      allow_nil? true
      public? true
    end
  end

  identities do
    identity :unique_file, [:tenant_id, :plugin_id, :digest]
  end
end
