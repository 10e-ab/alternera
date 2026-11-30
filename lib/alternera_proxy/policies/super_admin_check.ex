defmodule AlterneraProxy.Policies.SuperAdminCheck do
  @moduledoc """
  Ash policy check that returns true only when the actor is a super admin
  AND the installation has a PRO license AND the actor is not acting through
  an API key of a lower role.

  On Free tier, super admin bypasses are disabled — the actor is treated
  as a regular tenant admin.

  ## API keys

  A key acts with the lower of its own role and its user's
  (`AlterneraProxy.Accounts.EffectiveRole`). Every resource writes this check
  as a `bypass` ahead of its role floor (`Checks.ApiKeyInsufficientRole`), and
  a bypass that passes skips the floor: a super admin's `log_viewer` key
  wrote, deleted and regenerated passwords over the JSON:API. So as a policy
  check (`match?/3`) this passes for a signed-in super admin and for a
  `:super_admin` key only. A lower key gets no bypass and is judged by the
  policies below it, like any other user's key: it needs its user's enabled
  membership in the tenant.

  The one lower key that keeps the bypass is the assistant's own: a
  conversation key (`AlterneraProxy.Assistant.ConversationKey`, a key with a
  `conversation_id`) of role `:tenant_admin`. That is the key a super admin
  gets in a tenant they are not a member of, where no membership policy
  could pass; it is minted by the conversation's server, hidden from every
  key listing, and a person can neither create nor read one. A conversation
  key of a lower role is its user's membership's, and is judged by it.

  `user?/1` is the user-level question (the flag and the licence, no key),
  for code that works out the role itself.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts) do
    "actor is super admin, the installation is PRO licensed and any API key is a super_admin key"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(actor, _context, _opts), do: user?(actor) and key_allows?(actor)

  @doc """
  Whether the user is a super admin under the licensed bypass, whatever API
  key they authenticated with.
  """
  @spec user?(term()) :: boolean()
  def user?(nil), do: false

  def user?(actor) do
    Map.get(actor, :is_super_admin, false) == true and
      AlterneraProxy.Licensing.feature_enabled?(:super_admin_bypass)
  end

  # The key as `AlterneraProxy.Checks.ActorRoles.api_key/1` reads it; read
  # here directly so this module keeps depending on nothing but Licensing.
  defp key_allows?(%{__metadata__: %{api_key: %{role: :tenant_admin, conversation_id: id}}})
       when not is_nil(id),
       do: true

  defp key_allows?(%{__metadata__: %{api_key: %{role: role}}}), do: role == :super_admin
  defp key_allows?(_actor), do: true
end
