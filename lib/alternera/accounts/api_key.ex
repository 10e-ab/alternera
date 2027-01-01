defmodule Alternera.Accounts.ApiKey do
  @moduledoc """
  API key resource for programmatic authentication.

  A key with a `conversation_id` is a conversation key (spec 057): minted and
  revoked only by `Alternera.Assistant.ConversationKey`, never listed or
  managed through the UI, and read by the MCP endpoint to tell the assistant's
  own key from a person's. `conversation_id` is deliberately not an input of
  `:create` or `:update`: it is set only by the system-only
  `:create_for_conversation`, because the permission tool trusts it to route
  a request to a conversation.
  """
  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  require Logger

  alias Alternera.Policies.SuperAdminCheck

  postgres do
    table "api_keys"
    repo Alternera.Repo

    references do
      reference :conversation, on_delete: :delete
    end

    custom_indexes do
      index [:conversation_id], all_tenants?: true
    end
  end

  code_interface do
    domain Alternera.Accounts
    define :create
    define :update
    define :destroy
    define :create_for_conversation
    define :renew
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:tenant_id, :expires_at, :name, :user_id, :role, :default_tenant_id, :view_unmasked]

      change {AshAuthentication.Strategy.ApiKey.GenerateApiKey,
              prefix: :apikey, hash: :api_key_hash}

      # Force user_id from actor for User actors — prevents forging another user's keys.
      # System calls (authorize?: false, no User actor) may still pass user_id directly.
      change fn changeset, context ->
        if context.actor && context.actor.__struct__ == Alternera.Accounts.User do
          Ash.Changeset.force_change_attribute(changeset, :user_id, context.actor.id)
        else
          changeset
        end
      end

      validate fn changeset, _context ->
        expires_at = Ash.Changeset.get_attribute(changeset, :expires_at)

        if expires_at && DateTime.compare(expires_at, DateTime.utc_now()) == :lt do
          {:error, field: :expires_at, message: "must be in the future"}
        else
          :ok
        end
      end

      validate fn changeset, context ->
        role = Ash.Changeset.get_attribute(changeset, :role)
        tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
        validate_role_and_tenant(role, tenant_id, context.actor)
      end

      validate fn changeset, context ->
        validate_view_unmasked(changeset, context.actor)
      end
    end

    # A conversation key (spec 057), minted by `Assistant.ConversationKey`
    # with no actor: the caller has already decided the role and tenant, so
    # the user-facing role/tenant validations of `:create` do not apply.
    create :create_for_conversation do
      accept [:tenant_id, :expires_at, :name, :user_id, :role, :conversation_id]

      change {AshAuthentication.Strategy.ApiKey.GenerateApiKey,
              prefix: :apikey, hash: :api_key_hash}

      validate fn changeset, _context ->
        if is_nil(Ash.Changeset.get_attribute(changeset, :conversation_id)) do
          {:error, field: :conversation_id, message: "is required"}
        else
          :ok
        end
      end
    end

    update :renew do
      description "Move a conversation key's expiry (system only)."
      require_atomic? false
      accept [:expires_at]

      validate fn changeset, _context ->
        expires_at = Ash.Changeset.get_attribute(changeset, :expires_at)

        if expires_at && DateTime.compare(expires_at, DateTime.utc_now()) == :lt do
          {:error, field: :expires_at, message: "must be in the future"}
        else
          :ok
        end
      end
    end

    read :conversation_keys do
      description "Every conversation key (system only)."
      filter expr(not is_nil(conversation_id))
    end

    update :update do
      primary? true
      require_atomic? false
      accept [:name, :disabled, :role, :default_tenant_id, :view_unmasked]

      validate fn changeset, context ->
        role =
          Ash.Changeset.get_attribute(changeset, :role) ||
            Ash.Changeset.get_data(changeset, :role)

        tenant_id =
          Ash.Changeset.get_attribute(changeset, :tenant_id) ||
            Ash.Changeset.get_data(changeset, :tenant_id)

        validate_role_and_tenant(role, tenant_id, context.actor)
      end

      validate fn changeset, context ->
        validate_view_unmasked(changeset, context.actor)
      end
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Conversation keys are the system's alone. These sit ahead of the
    # super-admin bypass so not even a licensed super admin can mint one for
    # another user's conversation, stretch one's expiry or read one.
    policy action([:create_for_conversation, :renew, :conversation_keys]) do
      forbid_if always()
    end

    # Nor can anyone act on a conversation key as an ordinary key (FR-017):
    # for a user, whatever their role, it is as if it did not exist.
    policy [
      actor_attribute_equals(:__struct__, Alternera.Accounts.User),
      action_type([:read, :update, :destroy])
    ] do
      forbid_if expr(not is_nil(conversation_id))
      authorize_if always()
    end

    bypass {Alternera.Policies.SuperAdminCheck, []} do
      authorize_if always()
    end

    # Users can create their own API keys.
    # Ownership is enforced by the create action's change callback which
    # force-sets user_id from the actor (line 40) — not via policy filter,
    # because expr() filters cannot reference data on create actions in Ash.
    policy [
      actor_attribute_equals(:__struct__, Alternera.Accounts.User),
      action_type(:create)
    ] do
      authorize_if always()
    end

    # Users can read/update/destroy their own API keys, except the keys the
    # assistant minted for its conversations (spec 057, FR-017).
    policy [
      actor_attribute_equals(:__struct__, Alternera.Accounts.User),
      action_type([:read, :update, :destroy])
    ] do
      forbid_if expr(not is_nil(conversation_id))
      authorize_if expr(user_id == ^actor(:id))
    end
  end

  changes do
    # Disabling, re-roling or deleting a key must take effect on the next
    # request, not up to api_key_cache_ttl_ms later. A new key is in no cache,
    # but the copy that answers while the database is away has to learn of it.
    change Alternera.Accounts.Changes.InvalidateApiKeyCache,
      on: [:create, :update, :destroy]
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
    # Allow reads without tenant context for authentication
    global? true
  end

  attributes do
    uuid_primary_key :id

    attribute :api_key_hash, :binary do
      allow_nil? false
      sensitive? true
    end

    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
    end

    attribute :name, :string do
      allow_nil? true
      constraints max_length: 100
    end

    attribute :disabled, :boolean do
      allow_nil? false
      default false
      public? true
      description "Whether this API key is disabled"
    end

    attribute :role, :atom do
      allow_nil? false
      default :log_viewer
      public? true
      constraints one_of: [:super_admin, :tenant_admin, :developer, :log_viewer]
    end

    attribute :view_unmasked, :boolean do
      allow_nil? false
      default false
      public? true

      description """
      Whether this key may see the tenant's recorded data unmasked even \
      below the tenant_admin role, when the masking_access feature is \
      licensed (Alternera.MaskingAccess).
      """
    end

    timestamps()
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? true
      public? true
    end

    belongs_to :user, Alternera.Accounts.User do
      allow_nil? false
      public? true
    end

    belongs_to :default_tenant, Alternera.Accounts.Tenant do
      allow_nil? true
      public? true
    end

    belongs_to :conversation, Alternera.Assistant.Conversation do
      allow_nil? true
      public? false
    end
  end

  calculations do
    calculate :valid, :boolean, expr(expires_at > now() and not disabled)
  end

  identities do
    identity :unique_api_key, [:api_key_hash]
  end

  defp validate_role_and_tenant(_role, _tenant_id, nil), do: :ok

  defp validate_role_and_tenant(:super_admin, tenant_id, actor) do
    cond do
      # The licensed check, not the bare `is_super_admin` flag: on an
      # unlicensed installation the flag is honoured nowhere else
      # (`Alternera.Policies.SuperAdminCheck`), and a key stamped
      # `:super_admin` while unlicensed would still be capped to the
      # creator's actual membership by `Alternera.Accounts.EffectiveRole`
      # at use — but refusing it here means the key's OWN role tells the
      # truth about what its creator was, instead of a role no check will
      # ever honour.
      !SuperAdminCheck.user?(actor) ->
        {:error, field: :role, message: "only super admins can create super admin keys"}

      !is_nil(tenant_id) ->
        {:error, field: :role, message: "super admin keys cannot be scoped to a tenant"}

      true ->
        :ok
    end
  end

  defp validate_role_and_tenant(_role, nil, _actor) do
    {:error, field: :tenant_id, message: "a tenant must be selected"}
  end

  defp validate_role_and_tenant(role, tenant_id, actor) when not is_nil(actor) do
    validate_role_cap(role, tenant_id, actor)
  end

  # `view_unmasked` grants a key the right to see recorded values unmasked
  # even below tenant_admin (`Alternera.MaskingAccess`). Setting it to
  # `true` requires the `:masking_access` feature AND caps it by what the
  # actor writing it (the key's creator or editor) may themselves grant —
  # `MaskingAccess.user_permits_unmasked?/2`, the same USER-side rule a
  # reader is judged by, evaluated here for the WRITER and deliberately
  # ignoring any key the writer is currently using (mirrors
  # `validate_role_cap/3`, which caps a new key's role by the actor's
  # MEMBERSHIP role alone). A tenant-less key (`tenant_id` nil, i.e. a
  # `:super_admin` key) has no membership to check against, so it is allowed
  # only for a currently-licensed super admin. Clearing the flag back to
  # `false` is always allowed (a licence lapse must not lock an install into
  # a flag it can no longer clear).
  defp validate_view_unmasked(changeset, actor) do
    cond do
      not changing_view_unmasked_to_true?(changeset) ->
        :ok

      not Alternera.Licensing.feature_enabled?(:masking_access) ->
        {:error, field: :view_unmasked, message: "requires a license"}

      true ->
        tenant_id =
          Ash.Changeset.get_attribute(changeset, :tenant_id) ||
            Ash.Changeset.get_data(changeset, :tenant_id)

        view_unmasked_writer_permitted?(actor, tenant_id)
    end
  end

  defp view_unmasked_writer_permitted?(actor, nil) do
    if SuperAdminCheck.user?(actor) do
      :ok
    else
      {:error,
       field: :view_unmasked,
       message: "a key without a tenant may see masked values only for a super admin"}
    end
  end

  defp view_unmasked_writer_permitted?(actor, tenant_id) do
    if Alternera.MaskingAccess.user_permits_unmasked?(actor, tenant_id) do
      :ok
    else
      {:error,
       field: :view_unmasked, message: "you may not grant unmasked viewing beyond your own access"}
    end
  end

  defp changing_view_unmasked_to_true?(changeset) do
    Ash.Changeset.get_attribute(changeset, :view_unmasked) == true and
      Ash.Changeset.get_data(changeset, :view_unmasked) != true
  end

  defp validate_role_cap(role, tenant_id, actor) do
    # `:enabled_for_user_and_tenant` (the same read `EffectiveRole` and the
    # tenant-access checks use), not a bare filter: a disabled membership must
    # cap a new key exactly like having no membership at all, not like
    # whatever role the row still carries. Before this, disabling a
    # tenant_admin's membership and then having them (still authenticated
    # some other way) mint a new key let the key inherit the disabled role.
    query =
      Alternera.Accounts.UserTenantMembership
      |> Ash.Query.for_read(:enabled_for_user_and_tenant, %{
        user_id: actor.id,
        tenant_id: tenant_id
      })

    case Ash.read(query, actor: Alternera.SystemActor.new()) do
      {:ok, [membership | _]} ->
        if role_weight(role) <= role_weight(membership.role) do
          :ok
        else
          {:error, field: :role, message: "role exceeds your membership level in this tenant"}
        end

      {:ok, []} ->
        {:error, field: :tenant_id, message: "you are not a member of this tenant"}

      {:error, error} ->
        Logger.error(
          "Failed to verify tenant membership for API key role validation: #{inspect(error)}"
        )

        {:error, field: :tenant_id, message: "could not verify tenant membership"}
    end
  end

  @doc """
  The rank of a key or membership role: `super_admin` over `tenant_admin`
  over `developer` over `log_viewer`, and anything else `0`, so an unknown
  role outranks nothing. The one ordering behind both the cap on a key's role
  at creation and the effective role `AlterneraWeb.OperationalApiAccess`
  computes on every request.
  """
  @spec role_weight(atom()) :: 0..4
  def role_weight(:super_admin), do: 4
  def role_weight(:tenant_admin), do: 3
  def role_weight(:developer), do: 2
  def role_weight(:log_viewer), do: 1
  def role_weight(_), do: 0

  @doc """
  The id of the key that `api_key` names and the hash its row has when it is
  that key: what the API key strategy looks up and compares
  (`GenerateApiKey` writes them), for a caller that has the row already
  (`Proxy.SignInCopy`). `:error` for text that is no key.
  """
  @spec parse(String.t()) :: {:ok, String.t(), binary()} | :error
  def parse(api_key) when is_binary(api_key) do
    # 48 bytes are at most 65 characters in base 62, and a CRC32 at most 6.
    with [_prefix, middle, crc32] when byte_size(middle) <= 65 and byte_size(crc32) <= 6 <-
           String.split(api_key, "_", parts: 3),
         {:ok, <<random::binary-size(32), id::binary-size(16)>> = token} <-
           AshAuthentication.Base.bindecode62(middle),
         true <- AshAuthentication.Base.encode62(:erlang.crc32(token)) == crc32 do
      {:ok, Ecto.UUID.load!(id), :crypto.hash(:sha256, random <> id)}
    else
      _not_a_key -> :error
    end
  end

  @doc """
  The API key an actor authenticated with, or `nil` when it did not come from
  one. `AshAuthentication.Strategy.ApiKey` hangs the key's record on the
  user's `__metadata__`, and the tenant and role every surface judges a
  request by are read off it.

  The one place that knows that shape, and the only one: every site that used
  to match `__metadata__` by hand calls this — `AlterneraWeb`'s
  `OperationalApiAccess`, `TenantAccess`, `Plugs.RequireEnabledKeyTenant` and
  `Plugs.McpSessionTenant`, the `Checks.ApiKeyRole` and
  `Checks.ApiKeyInsufficientRole` policy checks, and the `Mcp.SessionTools`
  and `Mcp.ObservatoryTools` tools. They matched it in several slightly
  different ways, so a change to how the key rides along meant finding all of
  them; a `grep` for `Access.key(:__metadata__` is how the last four were
  found after the first pass claimed to have caught everything. Callers still
  say what they need of the key (a `role`, a binary `tenant_id`); what they no
  longer repeat is where to find it.
  """
  @spec from_actor(term()) :: map() | nil
  defdelegate from_actor(actor), to: Alternera.Checks.ActorRoles, as: :api_key
end
