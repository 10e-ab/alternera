defmodule AlterneraProxy.Resource.Verifiers.LookupKey do
  @moduledoc """
  Rule 4: a lookup key names an attribute that an identity on it alone makes
  unique; multitenancy makes the identity per tenant.
  """

  alias AlterneraProxy.Resource.Info
  alias AlterneraProxy.Resource.Verifiers

  @doc false
  def check(dsl, _identity) do
    case Info.lookup_key(dsl) do
      nil ->
        :ok

      key ->
        attribute? = Ash.Resource.Info.attribute(dsl, key) != nil
        identity? = Enum.any?(Ash.Resource.Info.identities(dsl), &(&1.keys == [key]))

        if attribute? and identity?,
          do: :ok,
          else:
            {:error,
             Verifiers.message(
               "4 (lookup key)",
               "lookup_key #{inspect(key)} must name an attribute with an identity on it alone, " <>
                 "e.g. `identities do identity #{inspect(key)}, [#{inspect(key)}] end`"
             )}
    end
  end
end
