defmodule AlterneraProxy.Resource.Transformers.Verify do
  @moduledoc """
  Runs the contract's rules (`AlterneraProxy.Resource.Verifiers`) once every
  other transformer has run, and fails the compile with one error naming the
  resource and each rule it breaks.
  """

  use Spark.Dsl.Transformer

  alias AlterneraProxy.Resource.Verifiers
  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  @impl true
  def transform(dsl) do
    case Verifiers.problems(dsl) do
      [] ->
        {:ok, dsl}

      problems ->
        module = Transformer.get_persisted(dsl, :module)

        {:error,
         DslError.exception(
           module: module,
           path: [:alternera_resource],
           message:
             "#{inspect(module)} breaks the resource contract:\n" <>
               Enum.map_join(problems, "\n", fn {_rule, message} -> "  * " <> message end)
         )}
    end
  end
end
