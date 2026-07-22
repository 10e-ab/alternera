defmodule ReactiveProxy.Accounts.User do
  @moduledoc """
  User resource for authentication and account management.
  """
  use Ash.Resource,
    otp_app: :reactive_proxy,
    domain: ReactiveProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication, AshJsonApi.Resource]

  alias ReactiveProxy.Accounts.UserTenantMembership

  authentication do
    add_ons do
      log_out_everywhere do
        apply_on_password_change? true
      end

      confirmation :confirm_new_user do
        monitor_fields [:email]
        confirm_on_create? true
        confirm_on_update? false
        require_interaction? true
        confirmed_at_field :confirmed_at
        auto_confirm_actions [:sign_in_with_magic_link, :reset_password_with_token]
        sender ReactiveProxy.Accounts.User.Senders.SendNewUserConfirmationEmail
      end
    end

    tokens do
      enabled? true
      token_resource ReactiveProxy.Accounts.Token
      signing_secret ReactiveProxy.Secrets
      store_all_tokens? true
      require_token_presence_for_authentication? true
    end

    strategies do
      password :password do
        identity_field :email
        hash_provider AshAuthentication.BcryptProvider
        registration_enabled? false

        resettable do
          sender ReactiveProxy.Accounts.User.Senders.SendPasswordResetEmail
          # these configurations will be the default in a future release
          password_reset_action_name :reset_password_with_token
          request_password_reset_action_name :request_password_reset_token
        end
      end

      api_key :api_key do
        api_key_relationship :valid_api_keys
        api_key_hash_attribute :api_key_hash
      end
    end
  end

  postgres do
    table "users"
    repo ReactiveProxy.Repo
  end

  json_api do
    type "user"

    routes do
      base "/users"
      index :api_read, route: "/search"
    end

    default_fields [
      :id,
      :email,
      :name,
      :is_super_admin,
      :disabled,
      :last_signed_in_at,
      :inserted_at
    ]
  end

  actions do
    defaults [:read, :create, :destroy]

    read :get_by_subject do
      description "Get a user by the subject claim in a JWT"
      argument :subject, :string, allow_nil?: false
      get? true
      prepare AshAuthentication.Preparations.FilterBySubject
    end

    read :by_id do
      description "Get a user by ID"
      get_by [:id]
    end

    update :change_password do
      # Use this action to allow users to change their password by providing
      # their current password and a new password.

      require_atomic? false
      accept []
      argument :current_password, :string, sensitive?: true, allow_nil?: false

      argument :password, :string,
        sensitive?: true,
        allow_nil?: false,
        constraints: [min_length: 8]

      argument :password_confirmation, :string, sensitive?: true, allow_nil?: false

      validate confirm(:password, :password_confirmation)

      validate {AshAuthentication.Strategy.Password.PasswordValidation,
                strategy_name: :password, password_argument: :current_password}

      change {AshAuthentication.Strategy.Password.HashPasswordChange, strategy_name: :password}
    end

    update :update do
      primary? true
      accept [:name, :email]
    end

    update :update_preferences do
      accept [:timezone, :auto_pause_on_expand, :pause_on_focus_lost]
      # Disable atomic updates to ensure expr-based policy authorization works correctly
      require_atomic? false
    end

    update :update_admin_status do
      accept [:is_super_admin, :disabled]

      # Disabling a user, or changing their super-admin status, must take effect
      # on the next request rather than after api_key_cache_ttl_ms.
      change {ReactiveProxy.Accounts.Changes.InvalidateApiKeyCache, field: :id}
      require_atomic? false
    end

    update :record_sign_in do
      description "Record the timestamp of a successful sign-in"
      accept []
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.change_attribute(changeset, :last_signed_in_at, DateTime.utc_now())
      end
    end

    update :set_current_tenant do
      accept [:current_tenant_id]
      require_atomic? false

      validate fn changeset, _context ->
        tenant_id = Ash.Changeset.get_attribute(changeset, :current_tenant_id)
        user_id = changeset.data.id

        # Check if user has membership in this tenant
        case UserTenantMembership.by_user_and_tenant(user_id, tenant_id,
               actor: ReactiveProxy.SystemActor.new()
             ) do
          {:ok, [_membership | _]} ->
            :ok

          _ ->
            {:error, field: :current_tenant_id, message: "You don't have access to this tenant"}
        end
      end
    end

    read :sign_in_with_password do
      description "Attempt to sign in using a email and password."
      get? true

      argument :email, :ci_string do
        description "The email to use for retrieving the user."
        allow_nil? false
      end

      argument :password, :string do
        description "The password to check for the matching user."
        allow_nil? false
        sensitive? true
      end

      # validates the provided email and password and generates a token
      prepare AshAuthentication.Strategy.Password.SignInPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    read :sign_in_with_token do
      # In the generated sign in components, we validate the
      # email and password directly in the LiveView
      # and generate a short-lived token that can be used to sign in over
      # a standard controller action, exchanging it for a standard token.
      # This action performs that exchange. If you do not use the generated
      # liveviews, you may remove this action, and set
      # `sign_in_tokens_enabled? false` in the password strategy.

      description "Attempt to sign in using a short-lived sign in token."
      get? true

      argument :token, :string do
        description "The short-lived sign in token."
        allow_nil? false
        sensitive? true
      end

      # validates the provided sign in token and generates a token
      prepare AshAuthentication.Strategy.Password.SignInWithTokenPreparation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    create :register_with_password do
      description "Register a new user with a email and password."

      argument :email, :ci_string do
        allow_nil? false
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # Sets the email from the argument
      change set_attribute(:email, arg(:email))

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      metadata :token, :string do
        description "A JWT that can be used to authenticate the user."
        allow_nil? false
      end
    end

    action :request_password_reset_token do
      description "Send password reset instructions to a user if they exist."

      argument :email, :ci_string do
        allow_nil? false
      end

      # creates a reset token and invokes the relevant senders
      run {AshAuthentication.Strategy.Password.RequestPasswordReset, action: :get_by_email}
    end

    read :get_by_email do
      description "Looks up a user by their email"
      get? true

      argument :email, :ci_string do
        allow_nil? false
      end

      filter expr(email == ^arg(:email))
    end

    update :reset_password_with_token do
      argument :reset_token, :string do
        allow_nil? false
        sensitive? true
      end

      argument :password, :string do
        description "The proposed password for the user, in plain text."
        allow_nil? false
        constraints min_length: 8
        sensitive? true
      end

      argument :password_confirmation, :string do
        description "The proposed password for the user (again), in plain text."
        allow_nil? false
        sensitive? true
      end

      # validates the provided reset token
      validate AshAuthentication.Strategy.Password.ResetTokenValidation

      # validates that the password matches the confirmation
      validate AshAuthentication.Strategy.Password.PasswordConfirmationValidation

      # Hashes the provided password
      change AshAuthentication.Strategy.Password.HashPasswordChange

      # Generates an authentication token for the user
      change AshAuthentication.GenerateTokenChange
    end

    read :sign_in_with_api_key do
      argument :api_key, :string, allow_nil?: false
      prepare AshAuthentication.Strategy.ApiKey.SignInPreparation
    end

    read :api_read do
      description "Paginated API read for users with search filtering"

      argument :email, :string do
        description "Filter by email (partial match, case-insensitive)"
      end

      argument :name, :string do
        description "Filter by name (partial match, case-insensitive)"
      end

      pagination offset?: true, default_limit: 100, max_page_size: 1000

      prepare fn query, _context ->
        require Ash.Query

        query = Ash.Query.sort(query, email: :asc)

        query =
          case Ash.Query.get_argument(query, :email) do
            nil -> query
            email -> Ash.Query.filter(query, contains(email, ^email))
          end

        case Ash.Query.get_argument(query, :name) do
          nil -> query
          name -> Ash.Query.filter(query, contains(name, ^name))
        end
      end
    end

    read :search_users do
      description "Search users by email or name. Supports partial matching."

      argument :email, :string do
        description "Filter by email (partial match, case-insensitive)"
      end

      argument :name, :string do
        description "Filter by name (partial match, case-insensitive)"
      end

      prepare fn query, _context ->
        require Ash.Query

        query = Ash.Query.sort(query, email: :asc)

        query =
          case Ash.Query.get_argument(query, :email) do
            nil -> query
            email -> Ash.Query.filter(query, contains(email, ^email))
          end

        case Ash.Query.get_argument(query, :name) do
          nil -> query
          name -> Ash.Query.filter(query, contains(name, ^name))
        end
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # Super admins can do anything with users
    bypass {ReactiveProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # System actors can access all resources (for background jobs, workers)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Allow users to read themselves or users who share a tenant with them
    policy action_type(:read) do
      authorize_if expr(id == ^actor(:id))
      authorize_if ReactiveProxy.Policies.SharesTenantWithActor
    end

    # Allow users to update their own preferences (actor must be the same user)
    bypass action(:update_preferences) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow users to set their current tenant
    bypass action(:set_current_tenant) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow users to change their own password
    bypass action(:change_password) do
      authorize_if expr(id == ^actor(:id))
    end

    # Allow recording sign-in for the user themselves (called during auth flow)
    bypass action(:record_sign_in) do
      authorize_if expr(id == ^actor(:id))
    end

    # Free tier is a single-user installation: the seeded default admin, which
    # can still be updated (see the self-service bypasses above). Creation is
    # already impossible there without this policy — the super-admin bypass is
    # PRO-gated and nothing else authorizes creates, so Ash's default deny
    # applies — but that is emergent, not stated. Spelling it out means adding
    # a create policy later (say, for tenant admins) cannot silently hand user
    # creation to Free-tier installations.
    policy action_type(:create) do
      forbid_unless {ReactiveProxy.Policies.FeatureEnabled, feature: :multi_user}
      authorize_if {ReactiveProxy.Policies.SuperAdminCheck, []}
    end

    # NOTE: no blanket default-deny policy here on purpose. Ash already denies
    # when no policy condition matches (the authorization expression is
    # "at least one non-bypass condition matched AND all matching policies
    # authorized", seeded false), so anything not covered above — create,
    # destroy, generic update — is still forbidden.
    #
    # A `policy always() do forbid_if always() end` block looks like belt-and-
    # braces but is actively harmful: its condition matches every request while
    # it can never authorize, so it ANDs away the action_type(:read) policy
    # above and denies self-reads too. That broke the profile/security tab
    # ("Failed to load user data") and therefore password changes for every
    # non-super-admin — which on a Free-tier installation is every user, since
    # the super-admin bypass is PRO-gated.
  end

  changes do
    # Deleting a user must revoke their cached API key authentications too.
    # Scoped to :destroy here; the disable path is on :update_admin_status
    # below, deliberately not on every update — record_sign_in and preference
    # writes fire during ordinary UI use and would flush the cache needlessly.
    change {ReactiveProxy.Accounts.Changes.InvalidateApiKeyCache, field: :id},
      on: [:destroy]
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? true
      public? true
      description "User's display name"
    end

    attribute :email, :ci_string do
      allow_nil? false
      public? true
    end

    attribute :hashed_password, :string do
      allow_nil? false
      sensitive? true
    end

    attribute :confirmed_at, :utc_datetime_usec

    attribute :is_super_admin, :boolean do
      description "System-wide administrator with access to all tenants"
      default false
      public? true
    end

    attribute :disabled, :boolean do
      description "Whether this user account is disabled"
      default false
      public? true
    end

    attribute :timezone, :string do
      description "User's preferred timezone for displaying dates/times"
      default "UTC"
      public? true
      constraints max_length: 100
    end

    attribute :auto_pause_on_expand, :boolean do
      description "Automatically pause updates when rows are expanded in the monitor"
      default false
      public? true
    end

    attribute :pause_on_focus_lost, :boolean do
      description "Pause live updates when browser window loses focus (may not work reliably on multi-monitor setups)"
      default true
      public? true
    end

    attribute :current_tenant_id, :uuid do
      description "The currently active tenant for this user's session"
      public? true
    end

    attribute :last_signed_in_at, :utc_datetime_usec do
      description "Timestamp of the user's last successful sign-in"
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    has_many :valid_api_keys, ReactiveProxy.Accounts.ApiKey do
      filter expr(valid)
    end

    has_many :tenant_memberships, ReactiveProxy.Accounts.UserTenantMembership

    belongs_to :current_tenant, ReactiveProxy.Accounts.Tenant do
      define_attribute? false
      source_attribute :current_tenant_id
    end
  end

  identities do
    identity :unique_email, [:email]
  end
end
