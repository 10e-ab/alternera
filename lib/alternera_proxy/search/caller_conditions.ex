defmodule AlterneraProxy.Search.CallerConditions do
  @moduledoc """
  The advanced-search conditions on who a row's caller was, for every
  resource that records one (`Proxy.RecordedCaller`): `caller_key`,
  `caller_name` and `usage_plan_id`, on HTTP exchanges and on the pipeline
  executions they copy them to. The catalogues
  (`Search.Fields.HttpExchange`, `Search.Fields.PipelineExecution`) offer
  them as the Caller and Usage Plan fields; the simple form's Caller box is
  `QueryBuilder.apply_caller_filter/2`.
  """

  import Ash.Query, only: [filter: 2]

  require Ash.Expr

  alias AlterneraProxy.Search.FieldOps
  alias AlterneraProxy.Search.QueryBuilder

  @doc """
  The caller's recorded name, or the key usage plans count it by
  (`user:<id>`, `subject:<issuer>:<subject>`). Negated, a row of no caller
  is kept, as a negated string field keeps its NULLs
  (`FieldOps.apply_string_field/5`).
  """
  @spec apply_caller(Ash.Query.t(), String.t(), String.t(), boolean()) :: Ash.Query.t()
  def apply_caller(query, operator, value, negate) do
    case caller_match(operator, value) do
      nil ->
        query

      match ->
        if FieldOps.negated?(operator, negate),
          do: filter(query, is_nil(caller_key) or not (^match)),
          else: filter(query, ^match)
    end
  end

  # NULL-safe: a caller recorded with a key and no name (a proxy user with
  # no display name) must read false on the name, not NULL, or the negation
  # above would drop its row.
  defp caller_match(op, value) when op in ["contains", "not_contains"] do
    pattern = "%#{QueryBuilder.escape_like_pattern(value)}%"

    Ash.Expr.expr(
      (not is_nil(caller_name) and ilike(caller_name, ^pattern)) or
        ilike(caller_key, ^pattern)
    )
  end

  defp caller_match(op, value) when op in ["eq", "not_eq"],
    do: Ash.Expr.expr((not is_nil(caller_name) and caller_name == ^value) or caller_key == ^value)

  defp caller_match(_op, _value), do: nil

  @doc """
  The usage plan the row was counted against, by the plan's current name:
  a plan deleted since matches no name (its id still does,
  `usage_plan_id`).

  The subquery needs no tenant predicate: it matches the row's own
  `usage_plan_id`, a uuid of a plan of the row's tenant, and the search is
  scoped to the tenant already. It is correlated, one probe of the
  `usage_plans` primary key per row with a plan.
  """
  @spec apply_usage_plan(Ash.Query.t(), String.t(), String.t(), boolean()) :: Ash.Query.t()
  def apply_usage_plan(query, operator, value, negate) do
    named =
      if operator in ["eq", "not_eq"],
        do:
          Ash.Expr.expr(
            fragment(
              "EXISTS (SELECT 1 FROM usage_plans p WHERE p.id = ? AND p.name = ?)",
              usage_plan_id,
              ^value
            )
          ),
        else:
          Ash.Expr.expr(
            fragment(
              "EXISTS (SELECT 1 FROM usage_plans p WHERE p.id = ? AND p.name ILIKE ?)",
              usage_plan_id,
              ^"%#{QueryBuilder.escape_like_pattern(value)}%"
            )
          )

    if FieldOps.negated?(operator, negate),
      do: filter(query, not (^named)),
      else: filter(query, ^named)
  end
end
