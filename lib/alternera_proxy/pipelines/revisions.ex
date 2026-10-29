defmodule AlterneraProxy.Pipelines.Revisions do
  @moduledoc """
  A pipeline as it was at one of its revisions, and the revisions an
  exchange's pipelines ran at.

  Every save that changes a pipeline takes the next `revision`
  (`Changes.BumpRevision`), and its version (`Pipeline.Version`, snapshot
  tracking) holds the whole definition with that revision in its
  `changes`. What runs records it: each execution its pipeline's
  (`pipeline_executions.pipeline_revision`), each exchange those of all
  the pipelines that ran on it, the ones its Call steps ran included
  (`http_exchanges.applied_pipeline_revisions`, `applied/1`). So an old
  exchange's pipeline is read back as it ran (`fetch/3`), not as it is
  now, and a deleted one still is.

  Versions are kept after the pipeline is deleted and are never pruned;
  that is what makes this work.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Pipelines.Pipeline
  alias Ash.Resource.Info, as: ResourceInfo

  @doc """
  The revisions of the pipelines in `matching_pipelines` (the engine's
  applied pipelines, each with its `execution_data`), and of every pipeline
  their Call steps ran, at any depth: `%{pipeline_id => revision}`. A
  pipeline without a revision (a compiled version compiled before
  revisions, a draft a preview ran) is left out.
  """
  @spec applied([map()] | term()) :: %{String.t() => pos_integer()}
  def applied(matching_pipelines) when is_list(matching_pipelines) do
    Enum.reduce(matching_pipelines, %{}, fn pipeline, acc ->
      id = Map.get(pipeline, :id) || Map.get(pipeline, "id")

      acc
      |> put_revision(id, Map.get(pipeline, :revision))
      |> put_called(steps_of(pipeline))
    end)
  end

  def applied(_other), do: %{}

  defp steps_of(pipeline) do
    case Map.get(pipeline, :execution_data) do
      %{summary: %{steps: steps}} when is_list(steps) -> steps
      _none -> []
    end
  end

  # A Call step's summary names the pipeline it ran and its revision; the
  # steps that pipeline ran are its `calls`.
  defp put_called(acc, steps) do
    Enum.reduce(steps, acc, fn
      %{} = step, acc ->
        acc =
          case Map.get(step, :summary) do
            %{pipeline_id: id} = summary ->
              put_revision(acc, id, Map.get(summary, :pipeline_revision))

            _other ->
              acc
          end

        case Map.get(step, :calls) do
          calls when is_list(calls) -> put_called(acc, calls)
          _none -> acc
        end

      _other, acc ->
        acc
    end)
  end

  defp put_revision(acc, id, revision)
       when not is_nil(id) and is_integer(revision) and revision > 0,
       do: Map.put_new(acc, to_string(id), revision)

  defp put_revision(acc, _id, _revision), do: acc

  @doc """
  The revision `exchange` recorded for `pipeline_id`, or nil (an exchange
  recorded before revisions, or the field not loaded).
  """
  @spec of_exchange(map(), String.t() | nil) :: pos_integer() | nil
  def of_exchange(exchange, pipeline_id) when is_binary(pipeline_id) do
    case Map.get(exchange, :applied_pipeline_revisions) do
      revisions when is_map(revisions) and not is_struct(revisions) ->
        revision_value(Map.get(revisions, pipeline_id))

      _not_loaded_or_none ->
        nil
    end
  end

  def of_exchange(_exchange, _pipeline_id), do: nil

  defp revision_value(revision) when is_integer(revision) and revision > 0, do: revision
  defp revision_value(_other), do: nil

  @doc """
  Pipeline `pipeline_id` of tenant `tenant_id` as it was at `revision`,
  read from the version of the save that made it: `{:ok, pipeline,
  saved_at}`, the pipeline a `%Pipeline{}` with the definition the version
  holds (`updated_at` the version's time; the editor's linked exchange
  copy and saved step outputs, which versions do not hold, empty), and
  `saved_at` when that save happened. `{:error, :not_found}` when no
  version holds the revision (a pipeline older than its versions); a
  failed read is logged and returned.

  Reads without authorization: the caller has checked that the viewer may
  read the tenant's pipelines.
  """
  @spec fetch(String.t(), String.t(), pos_integer()) ::
          {:ok, Pipeline.t(), DateTime.t()} | {:error, :not_found | term()}
  def fetch(tenant_id, pipeline_id, revision)
      when is_binary(tenant_id) and is_binary(pipeline_id) and is_integer(revision) do
    with {:ok, version} <- version(tenant_id, pipeline_id, revision) do
      {:ok, from_snapshot(pipeline_id, tenant_id, version.changes || %{}, version),
       version.version_inserted_at}
    end
  end

  # The oldest version that names the revision: a destroy repeats the last
  # one, and it is no save. The id breaks a tie within one instant, as
  # `DeletedNames` reads them.
  defp version(tenant_id, pipeline_id, revision) do
    query =
      Pipeline.Version
      |> Ash.Query.filter(
        version_source_id == ^pipeline_id and version_action_type != :destroy and
          fragment("(?->>'revision')::bigint = ?", changes, ^revision)
      )
      |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, [version]} ->
        {:ok, version}

      {:ok, []} ->
        {:error, :not_found}

      {:error, error} ->
        Logger.error(
          "Failed to read revision #{revision} of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        {:error, error}
    end
  end

  @doc """
  Saves the pipeline as it was at `revision`, as `actor`: every field its
  version holds that the update takes, as the version history's Restore
  writes it. The restore is a save of its own and takes the next revision.
  `origin` is the change's origin (`Changes.Meta`): the process restoring
  it, so its own live lists do not mark it as someone else's change.
  """
  @spec restore(String.t(), String.t(), pos_integer(), term(), pid() | nil) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def restore(tenant_id, pipeline_id, revision, actor, origin \\ nil) do
    # By name, as a version's keys are stored: a key for an attribute
    # since removed is left out, and no atom is made from stored data.
    accepted =
      Pipeline
      |> ResourceInfo.action(:update)
      |> Map.get(:accept, [])
      |> Map.new(&{Atom.to_string(&1), &1})

    with {:ok, version} <- version(tenant_id, pipeline_id, revision),
         {:ok, pipeline} <- Ash.get(Pipeline, pipeline_id, actor: actor, tenant: tenant_id) do
      params =
        for {key, value} <- version.changes || %{},
            name = Map.get(accepted, to_string(key)),
            name != nil,
            into: %{},
            do: {name, value}

      pipeline
      |> Ash.Changeset.for_update(:update, params,
        actor: actor,
        tenant: tenant_id,
        context: %{change_origin: origin}
      )
      |> Ash.update()
      |> tap(fn
        {:error, error} ->
          Logger.error(
            "Failed to restore revision #{revision} of pipeline #{pipeline_id}: #{inspect(error)}"
          )

        _ok ->
          :ok
      end)
    else
      {:error, error} = failed ->
        Logger.error(
          "Failed to restore revision #{revision} of pipeline #{pipeline_id}: #{inspect(error)}"
        )

        failed
    end
  end

  # A version's `changes` as the pipeline they describe: every attribute it
  # holds loaded as stored (`Ash.Type.cast_stored/3`, as the data layer
  # reads the row), every other one its default.
  defp from_snapshot(pipeline_id, tenant_id, changes, version) do
    attrs =
      Pipeline
      |> ResourceInfo.attributes()
      |> Map.new(fn attribute ->
        value =
          case fetch_change(changes, attribute.name) do
            {:ok, stored} -> load(attribute, stored, pipeline_id)
            :error -> literal_default(attribute)
          end

        {attribute.name, value}
      end)
      |> Map.merge(%{
        id: pipeline_id,
        tenant_id: tenant_id,
        inserted_at: nil,
        updated_at: version.version_inserted_at,
        linked_exchange_snapshot: nil,
        linked_exchange_snapshot_at: nil,
        step_outputs: %{}
      })

    struct(Pipeline, attrs)
  end

  defp fetch_change(changes, name) do
    case Map.fetch(changes, Atom.to_string(name)) do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(changes, name)
    end
  end

  defp load(_attribute, nil, _pipeline_id), do: nil

  defp load(attribute, stored, pipeline_id) do
    case Ash.Type.cast_stored(attribute.type, stored, attribute.constraints) do
      {:ok, value} ->
        value

      other ->
        Logger.warning(
          "Revision of pipeline #{pipeline_id}: #{attribute.name} could not be loaded " <>
            "(#{inspect(other)}), shown as stored"
        )

        stored
    end
  end

  # A default that is a value (not a function to call): what an attribute
  # the version does not hold reads as. A pipeline's are values.
  defp literal_default(%{default: default}) when is_function(default), do: nil

  defp literal_default(%{default: {module, function, args}})
       when is_atom(module) and is_atom(function) and is_list(args),
       do: nil

  defp literal_default(%{default: default}), do: default
end
