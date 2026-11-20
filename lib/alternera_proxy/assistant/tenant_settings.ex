defmodule AlterneraProxy.Assistant.TenantSettings do
  @moduledoc """
  A tenant's assistant settings: one row per tenant, read and written
  through `AlterneraProxy.Assistant.TenantConfig`. No row means the defaults
  (on, every member, no backends of its own).

    * `enabled` — whether the tenant offers the assistant at all.
    * `users` — who may use it: `:everyone` (every member), `:tenant_admins`,
      or `:chosen` (tenant admins and the members whose membership has
      `assistant_allowed`). A super admin always may.
    * `backends` — the tenant's own API backends, keyed by backend id with
      string keys: `"enabled"`, `"model"`, `"models"`, `"effort"`, `"tools"`, for
      `"anthropic_api"` `"prompt_caching"` (false switches it off) and, for
      `"openai_api"`, `"base_url"` and `"context_window"` (tokens). The coding agent CLI is never here: it
      runs on the proxy's machine and only the installation configures it.
    * `default_backend` — the backend a new conversation starts on when its
      user has not chosen one; nil leaves the installation's default.
    * `auto_approve` — the groups of card tools members may let run
      without a permission card (`Assistant.AutoApprove`); every group by
      default.
    * `notes` — the tenant admins' notes for the assistant, appended to its
      system prompt; at most 2,048 bytes (`notes_max_bytes/0`), blank
      stored as nil.
    * the two API keys, Vault-encrypted and write-only, set through the
      `:put` action's arguments the way `InstallationSettings` takes its
      own.

  Its own table rather than columns on `Accounts.Tenant`, so the keys stay
  out of the tenant's version history, its export and its settings cache.
  Its own history (`TenantSettings.Version`) keeps a snapshot of every
  save, with who made it: the switch, who may use it, the backends, the
  default backend, Suggest, the auto-approval ceiling and the notes. The two key columns are ignored
  by it (`ignore_attributes`), so a key never enters a version, not even
  encrypted.

  A conversation key may change none of it (`Validations.NotByAssistant`):
  the assistant may not choose who uses it, which keys it spends or where
  its requests go.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshPaperTrail.Resource]

  @fields [
    :enabled,
    :users,
    :backends,
    :default_backend,
    :pipeline_suggestions,
    :auto_approve,
    :notes
  ]

  @notes_max_bytes 2048

  @doc "The most bytes the tenant's notes may hold."
  @spec notes_max_bytes() :: pos_integer()
  def notes_max_bytes, do: @notes_max_bytes

  postgres do
    table "assistant_tenant_settings"
    repo AlterneraProxy.Repo

    # Rows saved before the ceiling existed allow every group, as no row does.
    migration_defaults auto_approve: ~s(["writes", "deletes", "settings", "trust", "outbound"])

    references do
      reference :tenant, on_delete: :delete
    end
  end

  paper_trail do
    change_tracking_mode(:snapshot)
    store_action_name?(true)
    reference_source?(false)
    attributes_as_attributes([:tenant_id])
    public_timestamps?(true)

    version_extensions(authorizers: [Ash.Policy.Authorizer])

    belongs_to_actor(:user, AlterneraProxy.Accounts.User,
      domain: AlterneraProxy.Accounts,
      allow_nil?: true
    )

    # The keys never enter a version, not even encrypted.
    ignore_attributes([
      :inserted_at,
      :updated_at,
      :anthropic_api_key_encrypted,
      :openai_api_key_encrypted
    ])
  end

  code_interface do
    domain AlterneraProxy.Assistant
    define :put
    define :for_tenant
  end

  actions do
    defaults [:read]

    read :for_tenant do
      description "The row of the query's tenant, if any."
      get? true
    end

    create :put do
      description """
      Upsert a tenant's assistant settings. The static `upsert_fields` leave
      both key columns out, so an upsert that passes no override keeps the
      stored keys; `TenantConfig.put/3` adds the key columns it means to
      touch.
      """

      upsert? true
      upsert_identity :unique_tenant
      upsert_fields @fields

      accept @fields

      argument :anthropic_api_key, :string do
        allow_nil? true
        sensitive? true
        description "New Anthropic API key. Blank or omitted keeps the stored one."
      end

      argument :clear_anthropic_api_key, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored Anthropic API key."
      end

      argument :openai_api_key, :string do
        allow_nil? true
        sensitive? true
        description "New OpenAI-compatible API key. Blank or omitted keeps the stored one."
      end

      argument :clear_openai_api_key, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored OpenAI-compatible API key."
      end

      change {AlterneraProxy.Accounts.Changes.SetEncryptedSecret,
              value_argument: :anthropic_api_key,
              clear_argument: :clear_anthropic_api_key,
              target_attribute: :anthropic_api_key_encrypted}

      change {AlterneraProxy.Accounts.Changes.SetEncryptedSecret,
              value_argument: :openai_api_key,
              clear_argument: :clear_openai_api_key,
              target_attribute: :openai_api_key_encrypted}

      validate one_of(:default_backend, ["claude_code", "anthropic_api", "openai_api"]),
        where: [present(:default_backend)]

      validate &__MODULE__.validate_notes_size/2

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: @fields ++ [:anthropic_api_key_encrypted, :openai_api_key_encrypted]}
    end
  end

  @doc false
  def validate_notes_size(changeset, _context) do
    case Ash.Changeset.get_attribute(changeset, :notes) do
      notes when is_binary(notes) and byte_size(notes) > @notes_max_bytes ->
        {:error,
         field: :notes,
         message: "is longer than #{@notes_max_bytes} bytes (#{byte_size(notes)} bytes)"}

      _ ->
        :ok
    end
  end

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

    # The settings say whose keys are spent and who may use them: a tenant
    # admin's, and a key acting for one needs that role too.
    policy action_type(:create) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
      description "Whether this tenant offers the assistant to its members."
    end

    attribute :users, :atom do
      allow_nil? false
      default :everyone
      public? true
      constraints one_of: [:everyone, :tenant_admins, :chosen]

      description "Who may use the assistant in this tenant: every member, tenant admins only, or tenant admins and the members chosen on the Members tab. A super admin always may."
    end

    attribute :backends, :map do
      allow_nil? false
      default %{}
      public? true

      description "The tenant's own API backends keyed by backend id (anthropic_api, openai_api), each with string keys enabled, model, models, image_models, pdf_models, effort, tools (compact for the compact tool list, all for every tool, none for compact on a local or private-network address and every tool elsewhere) prompt_caching for anthropic_api (false leaves out the cache fields; on by default) and, for openai_api, base_url and context_window (the model's context in tokens, from 2048 to 10000000; it sets when old tool results are cleared and how large one result may be). Their keys are stored apart and never returned."
    end

    attribute :default_backend, :string do
      allow_nil? true
      public? true

      description "The backend a member's new conversation starts on when they have not chosen one; nil keeps the installation's default."
    end

    attribute :pipeline_suggestions, :boolean do
      allow_nil? false
      default true
      public? true

      description "Whether the Text layouts (a pipeline's, a test's) offer Suggest here: a request that sends the text around the cursor to the member's API backend (`Assistant.Completion`). Each member may still turn it off for themselves."
    end

    attribute :auto_approve, {:array, :atom} do
      allow_nil? false
      default [:writes, :deletes, :settings, :trust, :outbound]
      public? true
      constraints items: [one_of: [:writes, :deletes, :settings, :trust, :outbound]]

      description "The groups of the assistant's card tools a member may let run without a permission card (writes, deletes, settings, trust, outbound); each member still chooses for themselves. Every group by default."
    end

    attribute :notes, :string do
      allow_nil? true
      public? true
      # Trimmed, and blank or whitespace only is stored as nil.
      constraints trim?: true, allow_empty?: false

      description "Notes from the tenant's administrators, appended to the assistant's system prompt; at most 2,048 bytes"
    end

    attribute :anthropic_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault-encrypted Anthropic API key of this tenant. Never exposed."
    end

    attribute :openai_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault-encrypted OpenAI-compatible API key of this tenant. Never exposed."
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
    # One row per tenant: the key is the tenant itself.
    identity :unique_tenant, [:tenant_id], all_tenants?: true
  end
end
