defmodule Alternera.Testing.Preparations.MaskApiScenarioExecutions do
  @moduledoc """
  Masks the scenario executions a JSON:API read answers with
  (`Alternera.Testing.ScenarioMasking`), on `:api_read` and `:api_get` only:
  the primary `:read` stays raw.
  """
  use Ash.Resource.Preparation

  alias Alternera.MaskingAccess
  alias Alternera.Testing.ScenarioMasking

  @impl true
  def prepare(query, _opts, context) do
    tenant_id = context.tenant || query.tenant || query.to_tenant

    Ash.Query.after_action(query, fn _query, records ->
      scope = MaskingAccess.scope(context.actor, tenant_id)
      {:ok, Enum.map(records, &ScenarioMasking.mask(&1, scope))}
    end)
  end
end
