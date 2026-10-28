defmodule AlterneraProxy.Testing.Preparations.MaskApiResults do
  @moduledoc """
  Masks a `AlterneraProxy.Testing.Test`'s response and matching data on the
  JSON:API read path only (`:api_read` / `:api_get`), per
  `AlterneraProxy.MaskingAccess`. The web test editor reads the primary
  `:read` action directly and must keep seeing raw values (it applies its
  own display masking) — never attach this to `:read`. See
  `AlterneraProxy.Testing.TestMasking.mask/2` for the rule.
  """

  use Ash.Resource.Preparation

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Testing.TestMasking

  @impl true
  def prepare(query, _opts, context) do
    tenant_id = context.tenant || query.tenant || query.to_tenant

    Ash.Query.after_action(query, fn _query, records ->
      scope = MaskingAccess.scope(context.actor, tenant_id)
      {:ok, Enum.map(records, &TestMasking.mask(&1, scope))}
    end)
  end
end
