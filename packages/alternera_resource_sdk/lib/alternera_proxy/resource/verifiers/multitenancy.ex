defmodule AlterneraProxy.Resource.Verifiers.Multitenancy do
  @moduledoc "Rule 1: attribute multitenancy on `tenant_id`, not global."

  alias AlterneraProxy.Resource.Verifiers
  alias Ash.Resource.Info, as: ResourceInfo

  @doc false
  def check(dsl, _identity) do
    strategy = ResourceInfo.multitenancy_strategy(dsl)
    attribute = ResourceInfo.multitenancy_attribute(dsl)
    global? = ResourceInfo.multitenancy_global?(dsl)

    if strategy == :attribute and attribute == :tenant_id and not global? do
      :ok
    else
      {:error,
       Verifiers.message(
         "1 (tenant scoping)",
         "the resource must use attribute multitenancy on :tenant_id with global? false " <>
           "(found strategy #{inspect(strategy)}, attribute #{inspect(attribute)}, " <>
           "global? #{inspect(global?)}); use AlterneraProxy.Resource sets it"
       )}
    end
  end
end
