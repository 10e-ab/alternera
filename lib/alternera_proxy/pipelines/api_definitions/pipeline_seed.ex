defmodule AlterneraProxy.Pipelines.ApiDefinitions.PipelineSeed do
  @moduledoc """
  An unsaved pipeline for an operation of an API definition that no
  pipeline implements: the drift report's "create pipeline" (the pipeline
  editor's `from_operation` seed, `PipelineEditorHost.new_pipeline/4`).

  It matches the operation one-to-one (`ApiDefinitions.Links`): the
  definition's first host (an exact one if it has one, else its
  `*.suffix`) as its host pattern, the operation's method, and its path
  after the definition's base path (`ApiDefinitions.BasePath.join/2`) as a
  `template` path condition. Its name is the operation's `operationId`,
  else `METHOD path`, and its description the `summary`. Its
  Implementation is the default for where the host comes in
  (`Flow.default_implementation/1` by `SiteUpstream.site/3`). Nothing is
  saved until the user saves it.
  """

  require Logger

  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.BasePath
  alias AlterneraProxy.Pipelines.ApiDefinitions.Operations
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.SiteUpstream

  @doc """
  The value of the editor's `from_operation` seed for `operation` of
  `definition_id`: `"<definition id> <METHOD> <path>"`.
  """
  @spec seed_value(String.t(), map()) :: String.t()
  def seed_value(definition_id, %{method: method, path: path}),
    do: "#{definition_id} #{method} #{path}"

  @doc """
  The seed's pipeline, read as `actor`: `{:ok, pipeline}` or
  `{:error, message}`.
  """
  @spec pipeline(String.t(), String.t(), term()) :: {:ok, Pipeline.t()} | {:error, String.t()}
  def pipeline(value, tenant_id, actor) do
    with [definition_id, method, path] <- String.split(value, " ", parts: 3),
         {:ok, definition} <- definition(definition_id, tenant_id, actor),
         %{} = operation <- operation(definition, method, path),
         {:ok, [_ | _] = hosts} <- ApiDefinitions.hosts(definition) do
      host = Enum.find(hosts, &(not String.starts_with?(&1, "*."))) || hd(hosts)
      path = BasePath.join(definition.base_path, operation.path)

      {:ok,
       %Pipeline{
         tenant_id: tenant_id,
         name: operation.operation_id || "#{operation.method} #{operation.path}",
         description: operation.summary,
         host_pattern: host,
         priority: 100,
         enabled: true,
         conditions: [
           %{"type" => "method", "operator" => "equals", "value" => operation.method},
           %{"type" => "path", "operator" => "template", "pattern" => path}
         ],
         before: [],
         implementation: Flow.default_implementation(SiteUpstream.site(tenant_id, host)),
         after: [],
         on_error: []
       }}
    else
      {:ok, []} -> {:error, "The API definition covers no hosts."}
      :error -> {:error, "The hosts of the API definition's reverse site could not be read."}
      {:error, message} when is_binary(message) -> {:error, message}
      _other -> {:error, "That operation is not in the API definition."}
    end
  end

  defp definition(id, tenant_id, actor) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        case Ash.get(AlterneraProxy.Pipelines.ApiDefinition, id, actor: actor, tenant: tenant_id) do
          {:ok, definition} ->
            {:ok, definition}

          {:error, error} ->
            Logger.warning("API definition #{id} for a pipeline seed: #{inspect(error)}")
            {:error, "API definition not found."}
        end

      :error ->
        {:error, "API definition not found."}
    end
  end

  defp operation(definition, method, path),
    do:
      Enum.find(Operations.list(definition.document), &(&1.method == method and &1.path == path))
end
