defmodule ReactiveProxy.Testing.Variable do
  @moduledoc """
  Variable resource for storing key-value pairs used in tests/probes.

  Variables can be global (available in all environments) or environment-specific.
  Secret variables have their values encrypted at rest and masked in API responses.

  ## Usage in Tests

  Variables are referenced using `{{VARIABLE_NAME}}` syntax in test fields like:
  - target_url
  - headers
  - request body

  ## Resolution Order

  When resolving a variable:
  1. Active environment variables
  2. Global variables
  3. Error if not found

  Environment variables override global variables with the same key.
  """

  require Logger

  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Testing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  @masked_value "••••••••"

  @doc "What a secret variable's value is shown and recorded as."
  @spec masked_value() :: String.t()
  def masked_value, do: @masked_value

  postgres do
    table "variables"
    repo ReactiveProxy.Repo

    identity_wheres_to_sql unique_global_key: "is_global = true",
                           unique_env_key: "is_global = false"
  end

  json_api do
    type "variable"

    routes do
      base "/tenants/:tenant_id/variables"
      get :read
      post :create
      patch :update
      delete :destroy, read_action: :read_for_api
      index :api_read
    end

    # Include display_value calculation in API responses
    default_fields [
      :id,
      :key,
      :display_value,
      :description,
      :is_secret,
      :is_global,
      :environment_id,
      :tenant_id,
      :inserted_at,
      :updated_at
    ]
  end

  code_interface do
    domain ReactiveProxy.Testing
    define :create
    define :read
    define :update
    define :destroy
    define :by_tenant, args: [:tenant_id]
    define :list_global
    define :list_by_environment, args: [:environment_id]
  end

  actions do
    defaults [:read]

    # Read action that ensures all fields are loaded (for JSON API operations)
    read :read_for_api do
      primary? false
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change ReactiveProxy.Testing.Changes.InvalidateVariableCache

      change after_action(fn _changeset, record, _context ->
               # Ensure timestamps are loaded for the JSON API response
               # If they're NotLoaded, use current time as fallback since record was just deleted
               record =
                 record
                 |> ensure_timestamp_loaded(:inserted_at)
                 |> ensure_timestamp_loaded(:updated_at)

               {:ok, record}
             end)
    end

    create :create do
      primary? true

      accept [
        :tenant_id,
        :key,
        :value,
        :description,
        :is_secret,
        :is_global,
        :environment_id
      ]

      # Extract tenant_id from route params for API requests
      change ReactiveProxy.RoutingRules.Changes.SetTenantFromRoute

      # Set tenant_id from context if not provided
      change fn changeset, context ->
        if Ash.Changeset.get_attribute(changeset, :tenant_id) do
          changeset
        else
          tenant_id =
            context.tenant || (context.actor && Map.get(context.actor, :current_tenant_id))

          if tenant_id do
            Ash.Changeset.change_attribute(changeset, :tenant_id, tenant_id)
          else
            changeset
          end
        end
      end

      # Encrypt secret values
      change fn changeset, _context ->
        is_secret = Ash.Changeset.get_attribute(changeset, :is_secret)
        value = Ash.Changeset.get_attribute(changeset, :value)

        if is_secret && value do
          encrypted = ReactiveProxy.Vault.encrypt!(value)

          changeset
          |> Ash.Changeset.force_change_attribute(:encrypted_value, encrypted)
          |> Ash.Changeset.force_change_attribute(:value, nil)
        else
          changeset
        end
      end

      change ReactiveProxy.Testing.Changes.InvalidateVariableCache
    end

    update :update do
      primary? true
      require_atomic? false

      accept [
        :key,
        :value,
        :description,
        :is_secret,
        :is_global,
        :environment_id
      ]

      # Handle secret changes
      change fn changeset, _context ->
        is_secret = Ash.Changeset.get_attribute(changeset, :is_secret)
        value = Ash.Changeset.get_attribute(changeset, :value)

        cond do
          is_secret && value ->
            # Value being updated for a secret
            encrypted = ReactiveProxy.Vault.encrypt!(value)

            changeset
            |> Ash.Changeset.force_change_attribute(:encrypted_value, encrypted)
            |> Ash.Changeset.force_change_attribute(:value, nil)

          is_secret == false && Ash.Changeset.changing_attribute?(changeset, :is_secret) &&
            Ash.Changeset.changing_attribute?(changeset, :value) && value ->
            # Converting to non-secret with a fresh value: the old ciphertext
            # is not needed, so an undecryptable one does not block the change.
            Ash.Changeset.force_change_attribute(changeset, :encrypted_value, nil)

          is_secret == false && Ash.Changeset.changing_attribute?(changeset, :is_secret) ->
            # Converting from secret to non-secret: decrypt the value
            current = Ash.Changeset.get_data(changeset, :encrypted_value)

            if current do
              case ReactiveProxy.Vault.safe_decrypt(current) do
                {:ok, decrypted} ->
                  changeset
                  |> Ash.Changeset.force_change_attribute(:value, decrypted)
                  |> Ash.Changeset.force_change_attribute(:encrypted_value, nil)

                {:error, reason} ->
                  Logger.error(
                    "[Variable] Cannot decrypt secret variable while converting to " <>
                      "non-secret (#{inspect(reason)}) — the CLOAK_KEY encryption key " <>
                      "likely changed since the value was saved"
                  )

                  Ash.Changeset.add_error(changeset,
                    field: :is_secret,
                    message:
                      "stored value cannot be decrypted (encryption key changed?) — " <>
                        "provide a new value to convert this variable"
                  )
              end
            else
              changeset
            end

          true ->
            changeset
        end
      end

      change ReactiveProxy.Testing.Changes.InvalidateVariableCache
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [key: :asc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [key: :asc])
    end

    read :list_global do
      description "List all global variables for a tenant"
      filter expr(is_global == true)
      prepare build(sort: [key: :asc])
    end

    read :list_by_environment do
      description "List all variables for a specific environment"
      argument :environment_id, :uuid, allow_nil?: false
      filter expr(environment_id == ^arg(:environment_id))
      prepare build(sort: [key: :asc])
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Feature gate: variables resource is accessible when the :variables
    # licensing feature is enabled, EXCEPT for `:destroy` — deleting a
    # variable moves the tenant toward the free-tier default (no stored
    # variables) and must stay possible after a licence lapse, so a tenant
    # holding variables is never permanently stuck on TenantDeletion's
    # `variables` blocker. The tenant_admin/test_admin role requirement for
    # destroy is unchanged — see the `[:update, :destroy]` policy below.
    #
    # NOTE: the three `bypass` policies above (AshAuthentication interaction,
    # super_admin via SuperAdminCheck, system actors) short-circuit before
    # this check, so those actors are NOT subject to the feature gate.
    # That is intentional: background workers must run regardless of
    # licensing, and super_admin bypass is itself controlled by the
    # :super_admin_bypass feature flag inside SuperAdminCheck.
    #
    # Any new `bypass` policy added above this line will likewise be exempt
    # from the :variables feature gate. If that is not the desired behavior
    # for a new actor type, gate it inside the bypass condition or place
    # the new policy below this block.
    #
    # IMPORTANT: `authorize_if always()` is intentional and load-bearing,
    # but for a subtle reason specific to Ash read action semantics.
    # `forbid_unless` returns :forbidden (feature off) or :unknown (feature
    # on, no opinion). :unknown alone leaves the action without an explicit
    # :authorized verdict, and Ash only converts the role policies' below
    # `authorize_if expr(...)` clauses into row-level SQL filters when the
    # action has already been granted authorization. Without the trailing
    # `authorize_if always()`, legitimate members would see `{:ok, []}`
    # (zero rows returned) on read instead of their tenant's variables.
    #
    # NB: for write resources where every action type is covered by an
    # explicit role policy below, this pattern is safe; on a resource where
    # some action paths are unguarded, `authorize_if always()` here would
    # over-authorize — a footgun if this pattern is copied elsewhere.
    policy action_type([:create, :read, :update]) do
      forbid_unless {ReactiveProxy.Policies.FeatureEnabled, feature: :variables}
      authorize_if always()
    end

    policy action_type(:create) do
      # `ActorTenantMembership` below only ever looks at the real membership
      # row — it has no opinion on a key's own role, so a `log_viewer` key of
      # a tenant_admin/test_admin user would otherwise pass it unchanged.
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if {ReactiveProxy.Checks.ActorTenantMembership,
                    roles: [:tenant_admin, :test_admin]}
    end

    policy action_type([:update, :destroy]) do
      forbid_if {ReactiveProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin, :test_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and role in [:tenant_admin, :test_admin]
                     )
                   )
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id)))
    end
  end

  validations do
    # Key must be uppercase with underscores and numbers only
    validate match(:key, ~r/^[A-Z0-9_]+$/) do
      message "must contain only uppercase letters, numbers, and underscores"
    end

    # Non-global variables must have an environment_id
    validate fn changeset, _context ->
      is_global = Ash.Changeset.get_attribute(changeset, :is_global)
      environment_id = Ash.Changeset.get_attribute(changeset, :environment_id)

      if is_global != true && is_nil(environment_id) do
        {:error, field: :environment_id, message: "is required when variable is not global"}
      else
        :ok
      end
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    uuid_primary_key :id

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 100
      description "Variable key (e.g., BASE_URL, API_KEY)"
    end

    attribute :value, :string do
      public? false
      description "Plaintext value for non-secret variables"
    end

    attribute :encrypted_value, :binary do
      public? false
      description "Encrypted value for secret variables"
    end

    attribute :description, :string do
      public? true
      constraints max_length: 500
      description "Optional description of the variable"
    end

    attribute :is_secret, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this variable contains sensitive data"
    end

    attribute :is_global, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this variable is available in all environments"
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, ReactiveProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :environment, ReactiveProxy.Testing.Environment do
      allow_nil? true
      public? true
      description "Environment this variable belongs to (nil for global variables)"
    end
  end

  calculations do
    calculate :display_value, :string do
      public? true
      description "Masked value for secrets, actual value for non-secrets"

      calculation fn records, _context ->
        Enum.map(records, fn record ->
          if record.is_secret do
            @masked_value
          else
            record.value
          end
        end)
      end
    end
  end

  identities do
    # Unique key per global scope
    identity :unique_global_key, [:tenant_id, :key],
      where: expr(is_global == true),
      message: "Global variable with this key already exists"

    # Unique key per environment
    identity :unique_env_key, [:tenant_id, :environment_id, :key],
      where: expr(is_global == false),
      message: "Variable with this key already exists in this environment"
  end

  # Ensure a timestamp field is loaded, using current time as fallback
  # This is needed for destroy actions where the record's timestamps may be NotLoaded
  defp ensure_timestamp_loaded(record, field) do
    case Map.get(record, field) do
      %Ash.NotLoaded{} -> Map.put(record, field, DateTime.utc_now())
      _ -> record
    end
  end

  @doc """
  Fetch the decrypted value for a variable.

  This function should only be used when substituting variables in test execution,
  never for API responses.

  Returns `{:error, :decrypt_failed}` when a secret's stored ciphertext no longer
  decrypts (the `CLOAK_KEY` changed since it was saved) and `{:error, :no_value}`
  when the variable holds nothing to substitute. The caller reports the failure:
  undecryptable keys are stale data that never fix themselves, so they are logged
  once per variable load rather than once per read.
  """
  def fetch_decrypted_value(variable) do
    cond do
      variable.is_secret && variable.encrypted_value ->
        case ReactiveProxy.Vault.safe_decrypt(variable.encrypted_value) do
          {:ok, plaintext} -> {:ok, plaintext}
          {:error, _reason} -> {:error, :decrypt_failed}
        end

      !variable.is_secret && not is_nil(variable.value) ->
        {:ok, variable.value}

      true ->
        {:error, :no_value}
    end
  end
end
