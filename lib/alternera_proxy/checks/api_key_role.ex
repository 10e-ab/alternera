defmodule AlterneraProxy.Checks.ApiKeyRole do
  @moduledoc """
  Ash policy check: `true` when the actor authenticated with an API key AND
  qualifies for one of `:roles` (or `:super_admin`, which passes any list).

  **With a resolvable tenant** (`AlterneraProxy.Checks.PolicyContext`, off the
  changeset/query/action-input): the actor's EFFECTIVE role in THAT tenant
  (`AlterneraProxy.Accounts.EffectiveRole`) — the lower of the key's own role
  and its user's CURRENT role there, the licensed super-admin bypass or an
  enabled membership. Reading only the key's stored role (as this check used
  to, always) let a key outlive a demotion, a disabled membership, a removed
  membership or a lapsed licence: the key still said `tenant_admin` long
  after its owner no longer was one.

  **With no resolvable tenant** (installation-wide tools — `list_tenants`,
  `switch_tenant`, Observatory's tools, none of which name one tenant to
  check a membership against): the key's OWN stored role, unchanged from
  before — except a key claiming `:super_admin` still needs the licensed
  bypass (`AlterneraProxy.Policies.SuperAdminCheck`), the same requirement
  every other super-admin path in this codebase enforces; a `:super_admin`
  key's role was never capped by a membership to begin with; the licence
  question is the only bar left on a genuinely tenant-less action.

  `nil` for `actor` and no-key (session) actors both answer `false` here —
  unchanged from before. A session actor is judged by the OTHER checks in
  the same policy, not this one.

  It asks through `AlterneraProxy.Checks.ActorRoles`, so the resources whose
  policies name it do not depend on the Accounts resources at compile time.
  """
  use Ash.Policy.SimpleCheck

  alias AlterneraProxy.Checks.ActorRoles
  alias AlterneraProxy.Checks.PolicyContext
  alias AlterneraProxy.Policies.SuperAdminCheck

  @impl Ash.Policy.Check
  def describe(opts) do
    roles = List.wrap(opts[:roles])
    "effective role is one of: #{Enum.join(roles, ", ")}"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, context, opts) do
    case ActorRoles.api_key(actor) do
      nil ->
        false

      key ->
        roles = List.wrap(opts[:roles])

        case PolicyContext.tenant_id(context) do
          nil -> tenantless_key_qualifies?(actor, key, roles)
          tenant_id -> ActorRoles.one_of?(actor, tenant_id, roles)
        end
    end
  end

  defp tenantless_key_qualifies?(actor, %{role: :super_admin}, _roles),
    do: SuperAdminCheck.match?(actor, %{}, [])

  defp tenantless_key_qualifies?(_actor, %{role: role}, roles), do: role in roles
end
