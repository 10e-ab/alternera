defmodule AlterneraProxy.Pipelines.ApiExamples.Generate do
  @moduledoc """
  **Generate examples** on a definition's Examples sub-tab: an example
  made from the schemas (`ApiDefinitions.ExampleGenerate`) for every
  operation that has none, under the key `generated/0`.

  `plan/3` says what a run would do, without writing: the operations it
  would make an example of, and how many it leaves because they have one
  already. `run/2` makes them, only those of the plan that was confirmed
  that still have none when it runs, each through the resource's create with its
  save checks (`ApiExamples.Validate`), so one refused is named and the
  rest are still made. An operation with any example, a detached one
  included, is left alone; so is every operation when the definition does
  not compile, since no schema can be read then.
  """

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.Pipelines.ApiDefinitions.ExampleGenerate
  alias AlterneraProxy.Pipelines.ApiExample
  alias AlterneraProxy.Pipelines.ApiExamples.Listing
  alias AlterneraProxy.Pipelines.YamlSource

  @key "generated"

  @type plan :: %{operations: [String.t()], with_examples: non_neg_integer()}
  @type result :: %{created: [struct()], failed: [%{operation: String.t(), reason: String.t()}]}

  @doc "The key a generated example is saved under."
  @spec key() :: String.t()
  def key, do: @key

  @doc """
  What a run would make for `definition`, which has `examples` already:
  `{:ok, plan}`, or `{:error, reason}` when the definition does not
  compile. `compiled` is the definition compiled, by a caller that has it
  (`Listing.compile/1`'s result); without it, it is compiled here.
  """
  @spec plan(map(), [struct()], keyword()) :: {:ok, plan()} | {:error, String.t()}
  def plan(definition, examples, opts \\ []) do
    case compiled(definition, opts) do
      %{"operations" => operations} ->
        have = MapSet.new(examples, & &1.operation)
        keys = Enum.map(operations, &(&1["method"] <> " " <> &1["path"]))
        {without, with} = Enum.split_with(keys, &(not MapSet.member?(have, &1)))
        {:ok, %{operations: without, with_examples: length(with)}}

      nil ->
        {:error, "#{definition.name} does not compile, so no schema can be read"}
    end
  end

  @doc """
  Makes an example of every operation of `definition` with none, as
  `opts` (`actor`, `tenant`): `{:ok, result}`, or `{:error, reason}` when
  the examples cannot be read or the definition does not compile.
  `operations` is the confirmed plan's list: only those are made, so an
  operation added since is not, nor one given an example since.
  `compiled` as in `plan/3`.
  """
  @spec run(map(), keyword()) :: {:ok, result()} | {:error, String.t()}
  def run(definition, opts) do
    compiled = compiled(definition, opts)
    {plan_opts, opts} = Keyword.split(opts, [:compiled, :operations])

    with {:ok, examples} <- read(definition, opts),
         {:ok, %{operations: operations}} <- plan(definition, examples, compiled: compiled) do
      operations =
        case Keyword.fetch(plan_opts, :operations) do
          {:ok, confirmed} -> Enum.filter(operations, &(&1 in confirmed))
          :error -> operations
        end

      result =
        Enum.reduce(operations, %{created: [], failed: []}, fn operation, acc ->
          case create(compiled, definition, operation, opts) do
            {:ok, example} ->
              %{acc | created: [example | acc.created]}

            {:error, reason} ->
              %{acc | failed: [%{operation: operation, reason: reason} | acc.failed]}
          end
        end)

      {:ok, %{created: Enum.reverse(result.created), failed: Enum.reverse(result.failed)}}
    end
  end

  defp compiled(definition, opts),
    do: Keyword.get_lazy(opts, :compiled, fn -> Listing.compile(definition) end)

  defp read(definition, opts) do
    case ApiExample.for_definition(definition.id, opts) do
      {:ok, examples} ->
        {:ok, examples}

      {:error, error} ->
        Logger.error(
          "Generate examples: the examples of #{definition.id} could not be read: " <>
            ErrorMessage.detailed(error)
        )

        {:error, "The examples could not be read: #{ErrorMessage.human(error)}"}
    end
  end

  defp create(compiled, definition, operation, opts) do
    with {:ok, body} <- scenario(compiled, definition, operation),
         {:ok, example} <-
           ApiExample.create(
             %{
               tenant_id: definition.tenant_id,
               api_definition_id: definition.id,
               operation: operation,
               key: @key,
               source: YamlSource.write(body)
             },
             opts
           ) do
      {:ok, example}
    else
      {:error, reason} when is_binary(reason) ->
        Logger.warning("Generate examples: #{operation} of #{definition.id} not made: #{reason}")
        {:error, reason}

      {:error, error} ->
        Logger.warning(
          "Generate examples: #{operation} of #{definition.id} not made: " <>
            ErrorMessage.detailed(error)
        )

        {:error, ErrorMessage.human(error)}
    end
  end

  defp scenario(compiled, definition, operation) do
    case ExampleGenerate.scenario(compiled, definition.document, operation) do
      {:ok, body} -> {:ok, body}
      :error -> {:error, "the definition has no operation #{operation}"}
    end
  end
end
