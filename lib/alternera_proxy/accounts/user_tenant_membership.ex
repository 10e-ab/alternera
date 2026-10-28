defmodule AlterneraProxy.Accounts.UserTenantMembership do
  @moduledoc """
  Links users to tenants with specific roles.
  This is the core of the RBAC system, defining what a user can do within a tenant.
  """

  use Ash.Resource,
    otp_app: :alternera_proxy,
    domain: AlterneraProxy.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshJsonApi.Resource]

  postgres do
    table "user_tenant_memberships"
    repo AlterneraProxy.Repo
  end

  json_api do
    type "membership"

    routes do
      base "/tenants/:tenant_id/memberships"
      index :api_read
      get :read
      patch :update
    end

    default_fields [
      :id,
      :role,
      :disabled,
      :view_unmasked,
      :user_id,
      :tenant_id,
      :joined_at,
      :updated_at
    ]
  end

  code_interface do
    domain AlterneraProxy.Accounts
    define :create
    define :update
    define :destroy
    define :by_user_and_tenant, args: [:user_id, :tenant_id]
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:user_id, :tenant_id, :role, :view_unmasked, :assistant_allowed]

      validate fn changeset, context ->
        validate_view_unmasked(changeset, context.actor)
      end
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:role, :disabled, :view_unmasked, :assistant_allowed]

      validate fn changeset, context ->
        validate_view_unmasked(changeset, context.actor)
      end

      # The assistant may not choose who uses it.
      validate {AlterneraProxy.Assistant.Validations.NotByAssistant, fields: [:assistant_allowed]}

      validate fn changeset, context ->
        validate_not_self_demotion(changeset, context.actor)
      end
    end

    read :api_read do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [joined_at: :asc])
      pagination offset?: true, default_limit: 100, max_page_size: 1000
    end

    read :by_tenant do
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(tenant_id == ^arg(:tenant_id))
      prepare build(sort: [joined_at: :asc])
    end

    read :by_user_and_tenant do
      argument :user_id, :uuid, allow_nil?: false
      argument :tenant_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id) and tenant_id == ^arg(:tenant_id))
    end

    # `disabled` revokes a user's access to one tenant without deleting the
    # row, so every surface that asks "may this user work in that tenant"
    # must exclude disabled memberships — the JSON:API router, the MCP
    # session plug and tools, the LiveView mount, the tenant switcher, the
    # switch route, the import page and the webhook controller. Hand-written
    # `disabled == false` clauses spread across all of them once let the
    # browser keep admitting a membership the API had already revoked, so the
    # three questions live here as read actions instead: a caller picks the
    # one it means and cannot forget the flag. `by_user_and_tenant` above
    # deliberately still sees disabled rows — `User.set_current_tenant`
    # validates that a membership row EXISTS, and membership administration
    # has to be able to see what it is re-enabling.
    read :enabled_for_user do
      argument :user_id, :uuid, allow_nil?: false
      filter expr(user_id == ^arg(:user_id) and disabled == false)
    end

    read :enabled_for_user_and_tenant do
      argument :user_id, :uuid, allow_nil?: false
      argument :tenant_id, :uuid, allow_nil?: false

      filter expr(
               user_id == ^arg(:user_id) and tenant_id == ^arg(:tenant_id) and disabled == false
             )
    end

    # For picking a tenant to work in rather than checking one: a membership
    # of a disabled tenant is no more usable than a disabled membership, and
    # returning one hides an enabled tenant further down the list.
    read :enabled_in_enabled_tenants do
      argument :user_id, :uuid, allow_nil?: false

      filter expr(user_id == ^arg(:user_id) and disabled == false and tenant.disabled == false)
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    # System actor bypass for internal operations (admin LiveViews)
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Super admins can manage all memberships
    bypass {AlterneraProxy.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # A create grants a role in a tenant, so it needs an enabled tenant_admin
    # membership in that tenant. The record does not exist yet, so the check
    # reads the changeset's tenant_id (`ActorTenantMembership`) rather than a
    # relationship expression. This used to be `actor_present()`, with the
    # role left to the members tab, which reads it when the page opens: an
    # admin removed while the page stayed open added themselves back.
    # Super admin bypass above handles admin users.
    #
    # Managing tenant memberships IS the multi_tenant feature (adding a second
    # user to a tenant), so the whole action is gated, not just specific
    # fields. The system-actor bypass above exempts seeding (default admin
    # membership creation) and background jobs.
    policy action_type(:create) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :multi_tenant}
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}
      authorize_if {AlterneraProxy.Checks.ActorTenantMembership, roles: [:tenant_admin]}
    end

    # Tenant admins can update memberships for their tenant.
    # Same licensing rationale as :create above.
    policy action_type(:update) do
      forbid_unless {AlterneraProxy.Policies.FeatureEnabled, feature: :multi_tenant}
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Destroy is deliberately NOT license-gated: removing a member moves back
    # toward the free-tier single-user shape, and must stay possible after a
    # license lapse (otherwise a downgraded tenant is stuck with its members).
    policy action_type(:destroy) do
      forbid_if {AlterneraProxy.Checks.ApiKeyInsufficientRole, roles: [:tenant_admin]}

      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end

    # Users can read their own memberships
    policy action_type(:read) do
      authorize_if expr(user_id == ^actor(:id))
      # Or if they're a tenant admin for the same tenant
      authorize_if expr(
                     exists(
                       tenant.memberships,
                       user_id == ^actor(:id) and disabled == false and role == :tenant_admin
                     )
                   )
    end
  end

  # A role, disable, unmask or removal reloads the member's open pages: each
  # read the membership when it mounted and would not ask again.
  changes do
    change {AlterneraProxy.Accounts.Changes.BroadcastAccessChanged, subject: :membership},
      on: [:update, :destroy]

    change AlterneraProxy.Accounts.Changes.DropAssistantStanding,
      on: [:create, :update, :destroy]
  end

  attributes do
    uuid_primary_key :id

    attribute :role, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:tenant_admin, :test_admin, :log_viewer]
      description "The user's role within this tenant"
    end

    attribute :disabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this membership is disabled"
    end

    attribute :view_unmasked, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this membership may see the tenant's recorded data unmasked \
      even below the tenant_admin role, when the masking_access feature is \
      licensed (AlterneraProxy.MaskingAccess).
      """
    end

    attribute :assistant_allowed, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this member may use the assistant when the tenant offers it to \
      chosen members only (AlterneraProxy.Assistant.TenantSettings users: \
      :chosen). Unused under the other choices.
      """
    end

    create_timestamp :joined_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :user, AlterneraProxy.Accounts.User do
      allow_nil? false
      public? true
    end

    belongs_to :tenant, AlterneraProxy.Accounts.Tenant do
      allow_nil? false
      public? true
    end
  end

  calculations do
    # Using expression calculations that leverage relationships is more efficient
    # than manual queries - Ash handles the batching and loading automatically
    calculate :user_email, :string, expr(user.email)
    calculate :tenant_name, :string, expr(tenant.name)
  end

  identities do
    identity :unique_user_tenant, [:user_id, :tenant_id]
  end

  # `view_unmasked` grants a membership below tenant_admin the right to see
  # recorded values unmasked (`AlterneraProxy.MaskingAccess`). Setting it to
  # `true` is gated the same way a role assignment is (`ApiKey.role_weight`
  # cap): the `:masking_access` feature must be licensed, and whoever is
  # writing it must ALREADY be allowed to see the tenant's data unmasked
  # themselves (a licensed super admin, an enabled tenant_admin membership,
  # or an enabled membership with its own `view_unmasked`) — the writer
  # cannot grant more than they hold. This applies on :create too, where the
  # base policy only checks the API key floor (see the :create policy
  # comment above) — the record does not exist yet for an `exists(...)`
  # expression, so this validation is where the check actually lives.
  # Clearing the flag back to `false` is always allowed (a licence lapse
  # must not lock a tenant into a flag it can no longer clear). The system
  # actor (seeding, background jobs) is exempt: it acts with no membership
  # of its own.
  # Removing or disabling your own membership is refused by the members tab;
  # demoting it was not refused anywhere, and the only admin of a tenant who
  # did so left nobody able to manage it (without a licensed super admin,
  # nobody at all). Held here so the members tab and the MCP tool agree.
  defp validate_not_self_demotion(changeset, %{id: actor_id}) do
    own? = changeset.data.user_id == actor_id

    cond do
      own? and Ash.Changeset.changing_attribute?(changeset, :role) and
        Ash.Changeset.get_attribute(changeset, :role) != :tenant_admin and
          changeset.data.role == :tenant_admin ->
        {:error, field: :role, message: "You cannot change your own role"}

      own? and Ash.Changeset.get_attribute(changeset, :disabled) == true and
          not changeset.data.disabled ->
        {:error, field: :disabled, message: "You cannot disable yourself"}

      true ->
        :ok
    end
  end

  defp validate_not_self_demotion(_changeset, _actor), do: :ok

  defp validate_view_unmasked(changeset, actor) do
    if changing_view_unmasked_to_true?(changeset) do
      cond do
        system_actor?(actor) ->
          :ok

        not AlterneraProxy.Licensing.feature_enabled?(:masking_access) ->
          {:error, field: :view_unmasked, message: "requires a license"}

        true ->
          tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)

          if AlterneraProxy.MaskingAccess.user_permits_unmasked?(actor, tenant_id) do
            :ok
          else
            {:error,
             field: :view_unmasked,
             message: "you may not grant unmasked viewing beyond your own access"}
          end
      end
    else
      :ok
    end
  end

  defp changing_view_unmasked_to_true?(changeset) do
    Ash.Changeset.get_attribute(changeset, :view_unmasked) == true and
      Ash.Changeset.get_data(changeset, :view_unmasked) != true
  end

  defp system_actor?(%{system: true}), do: true
  defp system_actor?(_actor), do: false
end
