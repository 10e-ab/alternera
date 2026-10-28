defmodule AlterneraProxy.MaskingAccess do
  @moduledoc """
  Answers "may this actor see the tenant's recorded data unmasked?".

  Masking is a display filter (`AlterneraProxy.DataMasker`): what is stored is
  the recorded value, and every surface that shows it — the monitor and
  search, the JSON:API, the MCP tools, a body download — substitutes the mask
  on the way out. This module is the one place that decides for whom that
  substitution is skipped, so the surfaces cannot disagree.

  Two independent things must both permit it:

    * **The user** — `user_permits_unmasked?/2` — a licensed super admin, an
      enabled membership with role `:tenant_admin`, or, with the licensed
      `:masking_access` feature, an enabled membership whose `view_unmasked`
      flag is set. A tenant admin configures the mask lists and could empty
      them, so masking their own view protects nothing; `view_unmasked`
      extends that same trust to a membership a tenant admin has explicitly
      named, below the role that would otherwise require.
    * **The key**, when the actor authenticated with one
      (`AlterneraProxy.Accounts.ApiKey.from_actor/1`): its own role reaches
      `:tenant_admin` (`:super_admin` only under the licensed bypass — a
      key's stored role is not itself proof of a live licence), or, with the
      feature, the key's own `view_unmasked` flag is set. No key (a
      session actor) never restricts further.

  **The assistant's conversation key** (an `ApiKey` with `conversation_id`,
  spec 057) has a third condition before the two above: the tenant's
  `assistant_data_access` level must be `:unmasked`. At `:masked` (and at
  `:config_only`, where the traffic tools are not offered at all) the
  assistant reads masked even though its key carries the user's role, so
  a tenant admin asking the assistant about a 401 does not send the real
  `Authorization` header to the agent's model provider unless the tenant
  chose that. At `:unmasked` the ordinary key and user rules decide, so the
  assistant never sees more than the person asking.

  `unmasked?/3`, `user_permits_unmasked?/3` and `scope/3` take an optional
  list of the user's enabled memberships from a read already made — see
  "Answering from memberships already read" in
  `AlterneraProxy.Accounts.EffectiveRole`.

  With the `:masking_access` feature OFF, a stored `view_unmasked` flag on
  either side is ignored, not cleared — the flag reappears if the feature is
  relicensed.

  Anything else is masked: no actor, the system actor, a disabled
  membership, a role or flag that does not reach the bar on either side. A
  membership that could not be read answers `false` after logging — masked
  is the safe degraded state.
  """

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Accounts.EffectiveRole
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Policies.SuperAdminCheck
  alias AlterneraProxy.Settings

  @doc """
  Whether `actor` may see `tenant_id`'s recorded data unmasked: the user side
  (`user_permits_unmasked?/2`) AND the key side, when the actor has one.
  """
  @spec unmasked?(term(), Ash.UUID.t() | String.t() | nil, [struct()] | nil) :: boolean()
  def unmasked?(actor, tenant_id, memberships \\ nil)

  def unmasked?(_actor, nil, _memberships), do: false

  def unmasked?(actor, tenant_id, memberships) do
    user_permits_unmasked?(actor, tenant_id, memberships) and
      key_permits_unmasked?(actor, tenant_id)
  end

  @doc """
  Whether the USER side of `unmasked?/2` allows seeing `tenant_id`'s
  recorded data unmasked, ignoring any API key the actor is currently
  authenticated with: a licensed super admin, an enabled membership with
  role `:tenant_admin`, or — with the `:masking_access` feature licensed —
  an enabled membership with `view_unmasked`. A membership that could not
  be read answers `false` after logging.

  Exposed for `AlterneraProxy.Accounts.ApiKey`'s create/update validation,
  which calls this alone (never `unmasked?/2`) to cap what a new or edited
  key's `view_unmasked` may be set to by what its owner may grant — the
  same convention `validate_role_cap/3` follows for a key's role, so a
  lower-role key currently in hand cannot itself widen what its holder may
  grant a new key.
  """
  @spec user_permits_unmasked?(term(), Ash.UUID.t() | String.t() | nil, [struct()] | nil) ::
          boolean()
  def user_permits_unmasked?(actor, tenant_id, memberships \\ nil) do
    case EffectiveRole.fetch_standing(actor, tenant_id, memberships) do
      {:ok, standing} -> standing_permits?(standing)
      {:error, _reason} -> false
    end
  end

  defp standing_permits?(%{role: :super_admin}), do: true
  defp standing_permits?(%{role: :tenant_admin}), do: true
  defp standing_permits?(%{view_unmasked: true}), do: Licensing.feature_enabled?(:masking_access)
  defp standing_permits?(_standing), do: false

  defp key_permits_unmasked?(actor, tenant_id) do
    case ApiKey.from_actor(actor) do
      nil ->
        true

      %{conversation_id: conversation_id} = key when is_binary(conversation_id) ->
        Settings.get_assistant_data_access(tenant_id) == :unmasked and
          (key_role_permits?(actor, key) or key_flag_permits?(key))

      key ->
        key_role_permits?(actor, key) or key_flag_permits?(key)
    end
  end

  defp key_role_permits?(actor, %{role: :super_admin}), do: SuperAdminCheck.match?(actor, %{}, [])

  defp key_role_permits?(_actor, %{role: role}),
    do: ApiKey.role_weight(role) >= ApiKey.role_weight(:tenant_admin)

  defp key_flag_permits?(%{view_unmasked: true}), do: Licensing.feature_enabled?(:masking_access)
  defp key_flag_permits?(_key), do: false

  @doc """
  The `t:AlterneraProxy.DataMasker.scope/0` `actor` reads `tenant_id`'s data
  under: `:unmasked` when `unmasked?/2`, the tenant id otherwise. It goes
  wherever a masking function takes a tenant id.
  """
  @spec scope(term(), Ash.UUID.t() | String.t() | nil, [struct()] | nil) ::
          AlterneraProxy.DataMasker.scope()
  def scope(actor, tenant_id, memberships \\ nil) do
    if unmasked?(actor, tenant_id, memberships), do: :unmasked, else: tenant_id
  end
end
