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
    * the two API keys, Vault-encrypted and write-only, set through the
      `:put` action's arguments the way `InstallationSettings` takes its
      own.

  Its own table rather than columns on `Accounts.Tenant`, so the keys stay
  out of the tenant's version history, its export and its settings cache.

  A conversation key may change none of it (`Validations.NotByAssistant`):
  the assistant may not choose who uses it, which keys it spends or where
  its requests go.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Assistant,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @fields [:enabled, :users, :backends, :default_backend, :pipeline_suggestions]

  postgres do
    table "assistant_tenant_settings"
    repo AlterneraProxy.Repo

    references do
      reference :tenant, on_delete: :delete
    end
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
        description "New model provider API key. Blank or omitted keeps the stored one."
      end

      argument :clear_anthropic_api_key, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored model provider API key."
      end

      argument :openai_api_key, :string do
        allow_nil? true
        sensitive? true
        description "New chat completions API key. Blank or omitted keeps the stored one."
      end

      argument :clear_openai_api_key, :boolean do
        allow_nil? false
        default false
        description "When true, removes the stored chat completions API key."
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

      validate {AlterneraProxy.Assistant.Validations.NotByAssistant,
                fields: @fields ++ [:anthropic_api_key_encrypted, :openai_api_key_encrypted]}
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

      description "The tenant's own API backends keyed by backend id (anthropic_api, openai_api), each with string keys enabled, model, models, effort, tools (compact for the compact tool list, all for every tool, none for compact on a local or private-network address and every tool elsewhere) prompt_caching for anthropic_api (false leaves out the cache fields; on by default) and, for openai_api, base_url and context_window (the model's context in tokens, from 2048 to 10000000; it sets when old tool results are cleared and how large one result may be). Their keys are stored apart and never returned."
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

    attribute :anthropic_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault-encrypted model provider API key of this tenant. Never exposed."
    end

    attribute :openai_api_key_encrypted, :binary do
      allow_nil? true
      sensitive? true
      public? false
      description "Vault-encrypted chat completions API key of this tenant. Never exposed."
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
