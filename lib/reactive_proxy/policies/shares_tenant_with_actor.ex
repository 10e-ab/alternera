defmodule ReactiveProxy.Policies.SharesTenantWithActor do
  @moduledoc """
  Policy filter check that passes when the target user shares at least one tenant
  with the actor AND the actor is a tenant_admin in that tenant.

  Generates an EXISTS subquery — no N+1 queries, no relationship preloading required.
  """

  use Ash.Policy.FilterCheck

  require Ash.Expr

  # Role value derived from the :tenant_admin atom so renames are compile-visible.
  # Ash.Expr.expr/1 does not support interpolation inside fragment strings,
  # so the table name is a literal in the SQL.
  @required_role to_string(:tenant_admin)

  @impl true
  def describe(_opts), do: "actor is tenant_admin in a shared tenant"

  @impl true
  def filter(_actor, _authorizer, _opts) do
    # `^actor(:id)` (template, filled by Ash) rather than eager `^actor.id`:
    # the generated `strict_check(nil, …)` probes this filter with a nil actor,
    # which must deny rather than raise on `nil.id`.
    Ash.Expr.expr(
      exists(
        tenant_memberships,
        tenant_id in fragment(
          "SELECT tenant_id FROM user_tenant_memberships WHERE user_id = ? AND role = ?",
          ^actor(:id),
          ^@required_role
        )
      )
    )
  end
end
