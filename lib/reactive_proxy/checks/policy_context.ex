defmodule ReactiveProxy.Checks.PolicyContext do
  @moduledoc """
  Reads the tenant a policy check is being asked about off the
  `Ash.Policy.Authorizer` struct handed to `Ash.Policy.SimpleCheck.match?/3`
  as `context`.

  The struct's `:subject` is whichever of `:query`, `:changeset` or
  `:action_input` the action actually built, and for a tenant-scoped
  resource (`multitenancy strategy: :attribute`) Ash stamps the tenant given
  at the call site (`tenant: tenant_id`) onto that subject's `.tenant` field.
  A handful of actions take it as a `tenant_id` argument or attribute
  instead (`RoutingRule.api_read`, `HttpExchange.search`, ...), so this
  falls back to that. `nil` when the action genuinely has no tenant
  (installation-wide MCP tools such as `list_tenants`) — callers hand `nil`
  straight to `ReactiveProxy.Accounts.EffectiveRole`, which already answers
  that correctly (only a licensed super admin has a role with no tenant).
  """

  @spec tenant_id(map()) :: String.t() | nil
  def tenant_id(%{subject: subject}) when not is_nil(subject) do
    subject_tenant(subject) || subject_tenant_field(subject)
  end

  def tenant_id(_context), do: nil

  defp subject_tenant(%{tenant: tenant_id}) when is_binary(tenant_id), do: tenant_id
  defp subject_tenant(_subject), do: nil

  defp subject_tenant_field(%Ash.Changeset{} = changeset),
    do: Ash.Changeset.get_attribute(changeset, :tenant_id)

  defp subject_tenant_field(%Ash.Query{} = query), do: Ash.Query.get_argument(query, :tenant_id)

  defp subject_tenant_field(%Ash.ActionInput{} = action_input),
    do: Ash.ActionInput.get_argument(action_input, :tenant_id)

  defp subject_tenant_field(_subject), do: nil
end
