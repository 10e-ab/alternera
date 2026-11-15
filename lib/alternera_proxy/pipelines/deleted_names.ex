defmodule AlterneraProxy.Pipelines.DeletedNames do
  @moduledoc """
  The name a deleted pipeline last had, read from its versions.

  A recorded exchange keeps the ids of the pipelines that applied to it
  (`applied_pipeline_ids`), and a pipeline can be deleted afterwards. Its
  versions (`Pipeline.Version`, kept after the destroy) still carry every
  name it had: snapshot tracking stores the whole pipeline in every
  version, so the latest version that has a `name` in its changes holds the
  last one. The versions of a deleted pipeline go once the tenant's
  retention has dropped its recordings (`AlterneraProxy.DeletedVersionPruner`);
  what still names it after that, a store of its own, gets no name.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.CalledPipelines
  alias AlterneraProxy.Pipelines.Pipeline

  @doc """
  The last name of the pipeline `pipeline_id` in tenant `tenant_id`, or nil
  when no version records one (or the versions could not be read, which is
  logged).
  """
  @spec last_name(String.t(), String.t() | nil) :: String.t() | nil
  def last_name(pipeline_id, tenant_id) do
    # The id breaks a tie between versions written in the same instant.
    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id == ^pipeline_id)
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)

    case Ash.read(query, read_opts(tenant_id)) do
      {:ok, versions} ->
        Enum.find_value(versions, &name_in/1)

      {:error, error} ->
        Logger.error(
          "Failed to read the versions of deleted pipeline #{pipeline_id}: #{inspect(error)}"
        )

        nil
    end
  end

  @doc """
  The last names of the deleted pipelines among `pipeline_ids`, one read for
  all of them: `%{pipeline_id => name}`, without the ids no version names
  (or when the versions could not be read, which is logged).
  """
  @spec last_names([String.t()], String.t() | nil) :: %{String.t() => String.t()}
  def last_names([], _tenant_id), do: %{}

  def last_names(pipeline_ids, tenant_id) when is_list(pipeline_ids) do
    ids = Enum.uniq(pipeline_ids)

    # As in `last_name/2`, the id breaks a tie within one instant.
    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id in ^ids)
      |> Ash.Query.sort(version_inserted_at: :desc, id: :desc)

    case Ash.read(query, read_opts(tenant_id)) do
      {:ok, versions} ->
        # Newest first, so the first name seen per pipeline is its last.
        Enum.reduce(versions, %{}, fn version, acc ->
          case name_in(version) do
            nil -> acc
            name -> Map.put_new(acc, version.version_source_id, name)
          end
        end)

      {:error, error} ->
        Logger.error(
          "Failed to read the versions of deleted pipelines #{inspect(ids)}: #{inspect(error)}"
        )

        %{}
    end
  end

  @doc """
  Puts the last name of each execution's pipeline that no longer exists on
  the execution: an execution whose `pipeline` was loaded as nil but which
  has a `pipeline_id`. A `PipelineExecution` carries it as its
  `:deleted_pipeline_name` metadata (`Ash.Resource.put_metadata/3`), the
  plain map a live broadcast carries as a `:deleted_pipeline_name` key;
  `deleted_name/1` reads either. One read for all of them.

  The pipelines the executions' Call steps called that still exist go on
  them too (`CalledPipelines.put_on_executions/2`), so every view that
  names its executions' pipelines can link a Call step to the one it
  called.
  """
  @spec put_on_executions([struct()], String.t() | nil) :: [struct()]
  def put_on_executions(executions, tenant_id) when is_list(executions) do
    missing =
      for %{pipeline: nil, pipeline_id: id} <- executions, is_binary(id), uniq: true, do: id

    names = last_names(missing, tenant_id)

    executions
    |> Enum.map(fn
      %{pipeline: nil, pipeline_id: id} = execution when is_map_key(names, id) ->
        put_deleted_name(execution, Map.fetch!(names, id))

      execution ->
        execution
    end)
    |> CalledPipelines.put_on_executions(tenant_id)
  end

  @doc "The name `put_on_executions/2` put on an execution, or nil."
  @spec deleted_name(map()) :: String.t() | nil
  def deleted_name(%{__metadata__: %{deleted_pipeline_name: name}}), do: name
  def deleted_name(%{deleted_pipeline_name: name}), do: name
  def deleted_name(_execution), do: nil

  defp put_deleted_name(%{__metadata__: _} = execution, name),
    do: Ash.Resource.put_metadata(execution, :deleted_pipeline_name, name)

  defp put_deleted_name(execution, name), do: Map.put(execution, :deleted_pipeline_name, name)

  defp read_opts(nil), do: [authorize?: false]
  defp read_opts(tenant_id), do: [authorize?: false, tenant: tenant_id]

  defp name_in(%{changes: %{"name" => name}}) when is_binary(name) and name != "", do: name
  defp name_in(%{changes: %{name: name}}) when is_binary(name) and name != "", do: name
  defp name_in(_version), do: nil
end
