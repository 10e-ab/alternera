defmodule AlterneraProxy.Resource.Verifiers.Cache do
  @moduledoc """
  Rule 8: `cache` is `false`, `true` or `[ttl_ms: n]` with a positive integer n.
  """

  alias AlterneraProxy.Resource.Verifiers
  alias Spark.Dsl.Extension

  @doc false
  def check(dsl, _identity) do
    case Extension.get_opt(dsl, [:alternera_resource], :cache, false) do
      value when is_boolean(value) ->
        :ok

      [ttl_ms: ttl] when is_integer(ttl) and ttl > 0 ->
        :ok

      other ->
        {:error,
         Verifiers.message(
           "8 (cache)",
           "cache must be false, true or [ttl_ms: n] with n a positive integer " <>
             "(found #{inspect(other)})"
         )}
    end
  end
end
