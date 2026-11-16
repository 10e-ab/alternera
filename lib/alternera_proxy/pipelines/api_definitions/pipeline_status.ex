defmodule AlterneraProxy.Pipelines.ApiDefinitions.PipelineStatus do
  @moduledoc """
  Where one saved pipeline stands against the tenant's API definitions,
  for the API section of its flow and editor: per definition whose hosts
  and base path it answers (`Drift.under?/2`, `BasePath.under?/2`), one
  entry, by name.

  An entry's `state`:

    * `:implements`: the pipeline is the endpoint of one or more of the
      definition's operations (`Drift.report/2`, saved side); `operations`
      lists them with their drift;
    * `:wraps`: it is in the chain of one or more operations, but another
      pipeline answers them; `operations` lists them;
    * `:addable`: no operation reaches it and `AddPipeline.check/4` has
      operations to add;
    * `{:skip, reason}`: no operation reaches it and it cannot be added,
      with `AddPipeline.check/4`'s reason.

  No entry at all means no definition covers the pipeline's host and path:
  the place to generate one.

  The report is the saved side's, as the APIs tab's Drift shows it: the
  stored definition against the stored pipelines.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.AddPipeline
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Contract
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift

  @log "[ApiDefinitions.PipelineStatus]"

  @type operation :: %{key: String.t(), drift?: boolean(), differing: non_neg_integer()}
  @type entry :: %{
          id: String.t(),
          name: String.t(),
          state: :implements | :wraps | :addable | {:skip, String.t()},
          operations: [operation()]
        }

  @doc "The entries of `pipeline` (a stored pipeline), read as `user` of `tenant_id`."
  @spec of(map(), String.t(), term()) :: [entry()]
  def of(pipeline, tenant_id, user) do
    case ApiDefinition.list_for_tenant(tenant_id, actor: user, tenant: tenant_id) do
      {:ok, definitions} ->
        for definition <- Enum.sort_by(definitions, & &1.name),
            {:ok, hosts} <- [ApiDefinitions.hosts(definition)],
            Drift.under?(pipeline, hosts) and BasePath.under?(pipeline, definition.base_path),
            entry = entry(definition, hosts, pipeline),
            entry != nil,
            do: entry

      {:error, error} ->
        Logger.error(
          "#{@log} the API definitions of tenant #{tenant_id} could not be read: #{inspect(error)}"
        )

        []
    end
  end

  defp entry(definition, hosts, pipeline) do
    case Drift.report(definition) do
      {:ok, report} ->
        implements = for row <- report.operations, endpoint?(row, pipeline), do: operation(row)

        wraps =
          for row <- report.operations,
              not endpoint?(row, pipeline),
              Enum.any?(row.link.chain, &(&1.id == pipeline.id)),
              do: operation(row)

        base = %{id: definition.id, name: definition.name}

        cond do
          implements != [] ->
            Map.merge(base, %{state: :implements, operations: implements})

          wraps != [] ->
            Map.merge(base, %{state: :wraps, operations: wraps})

          true ->
            Map.merge(base, %{state: add_state(definition, hosts, pipeline), operations: []})
        end

      {:error, message} ->
        Logger.error(
          "#{@log} the drift of API definition #{definition.id} could not be read: #{message}"
        )

        nil
    end
  end

  defp endpoint?(%{link: %{endpoint: %{id: id}}}, %{id: id}), do: true
  defp endpoint?(_row, _pipeline), do: false

  defp operation(row) do
    %{
      key: row.operation.key,
      drift?: row.drift?,
      differing: Enum.count(row.facts, &(&1.status != :same))
    }
  end

  defp add_state(definition, hosts, pipeline) do
    case AddPipeline.check(
           definition.document,
           pipeline,
           Contract.of(pipeline),
           {hosts, definition.base_path}
         ) do
      {:ok, _additions} -> :addable
      {:skip, reason} -> {:skip, reason}
    end
  end
end
