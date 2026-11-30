defmodule AlterneraProxy.Policies.SharesTenantWithActor do
  @moduledoc """
  Policy filter check that passes when the target user shares at least one tenant
  with the actor AND the actor is a tenant_admin in that tenant. The actor's
  membership must not be disabled: a disabled membership grants nothing on
  any surface, as in the policies on `UserTenantMembership`. The target
  user's membership may be: an admin still sees the members they disabled.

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
    # The membership test is one whole-boolean fragment rather than
    # `tenant_id in fragment("SELECT ...")`. The `in` form makes AshPostgres
    # emit `tenant_id = ANY((SELECT ...)::uuid[])`, and Postgres cannot cast a
    # subquery result to an array type — it fails at query time with
    # "cannot cast type uuid to uuid[]". Writing `IN (SELECT ...)` inside the
    # fragment keeps it a plain subquery predicate.
    Ash.Expr.expr(
      exists(
        tenant_memberships,
        fragment(
          "? IN (SELECT tenant_id FROM user_tenant_memberships WHERE user_id = ? AND role = ? AND disabled = false)",
          tenant_id,
          type(^actor(:id), :uuid),
          ^@required_role
        )
      )
    )
  end
end
