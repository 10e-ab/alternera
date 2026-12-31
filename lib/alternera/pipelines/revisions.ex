defmodule Alternera.Pipelines.Revisions do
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

  That works because versions outlive what they describe: a pipeline that
  exists keeps every version, and a deleted one keeps its versions until
  the tenant's retention has dropped every recording that could name it
  and no release holds it (`Alternera.DeletedVersionPruner`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.StepOutcomes
  alias Alternera.Repo
  alias Ash.Resource.Info, as: ResourceInfo
  alias Ecto.Adapters.SQL

  # What a version must hold to stand for its pipeline. A version written
  # before snapshot tracking holds only what that save changed, and reads
  # back as a pipeline with no name or no steps.
  @whole ~w(name implementation)

  # What a version does not hold of the row (`paper_trail`'s
  # `ignore_attributes`).
  @not_versioned ~w(inserted_at updated_at linked_exchange_snapshot linked_exchange_snapshot_at
                    step_outputs released_revision)

  @doc """
  The revisions of the pipelines in `matching_pipelines` (the engine's
  applied pipelines, each with its `execution_data`), and of every pipeline
  their Call steps ran, at any depth: `%{pipeline_id => revision}`. A
  pipeline without a revision (a compiled version compiled before
  revisions, a draft a preview ran) is left out.
  """
  @spec applied([map()] | term()) :: %{String.t() => pos_integer()}
  def applied(matching_pipelines) when is_list(matching_pipelines) do
    # Built already where the recorder asks (`StepOutcomes.build/1`).
    matching_pipelines
    |> StepOutcomes.build()
    |> Enum.reduce(%{}, fn pipeline, acc ->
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
  failed read is logged and returned. Of several versions naming the
  revision a whole one is taken (`pin/2`).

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

  @doc """
  `fetch/3` for a revision that is to run or leave the tenant: `{:error,
  :partial}` for a version that does not hold the whole pipeline, which
  `fetch/3` still shows in a history.
  """
  @spec fetch_whole(String.t(), String.t(), pos_integer()) ::
          {:ok, Pipeline.t(), DateTime.t()} | {:error, :not_found | :partial | term()}
  def fetch_whole(tenant_id, pipeline_id, revision) do
    with {:ok, version} <- version(tenant_id, pipeline_id, revision) do
      if whole?(version) do
        {:ok, from_snapshot(pipeline_id, tenant_id, version.changes, version),
         version.version_inserted_at}
      else
        {:error, :partial}
      end
    end
  end

  @doc """
  Makes sure every pipeline of `set` (pipeline id => revision) can be read
  back at its revision, in the caller's transaction: a pipeline still at
  that revision whose version is missing or partial gets a whole one, copied
  from its row, so a revision pinned before the pipeline's next save
  outlives that save. Its action is an `update`, as a save's, by nobody.

  `{:error, {:unreadable_revisions, ids}}` for a pipeline that has moved on
  from a revision no whole version holds: nothing can bring that one back. A
  deleted pipeline is no one's concern here; it has no row to release.
  """
  @spec pin(String.t(), %{String.t() => pos_integer()}) :: :ok | {:error, term()}
  def pin(tenant_id, set) when is_binary(tenant_id) and is_map(set) do
    tenant = Ecto.UUID.dump!(tenant_id)

    with {:ok, _written} <- write_missing(tenant, set),
         {:ok, %{rows: rows}} <- unpinnable(tenant, set) do
      case rows do
        [] -> :ok
        _rows -> {:error, {:unreadable_revisions, List.flatten(rows)}}
      end
    end
  end

  @doc """
  The revisions of a pipeline a whole version holds, the ones `pin/2`
  accepts for a pipeline that has moved on, ascending; `{:error, error}`
  logged.
  """
  @spec whole_revisions(String.t(), String.t()) :: {:ok, [pos_integer()]} | {:error, term()}
  def whole_revisions(tenant_id, pipeline_id) do
    case SQL.query(
           Repo,
           """
           SELECT DISTINCT (v.changes ->> 'revision')::bigint AS revision
           FROM pipelines_versions v
           WHERE v.tenant_id = $1 AND v.version_source_id = $2
             AND v.version_action_type <> 'destroy'
             AND v.changes ? 'revision'
             AND v.changes ?& $3::text[]
           ORDER BY revision
           """,
           [Ecto.UUID.dump!(tenant_id), Ecto.UUID.dump!(pipeline_id), @whole]
         ) do
      {:ok, %{rows: rows}} ->
        {:ok, List.flatten(rows)}

      {:error, error} ->
        Logger.error("Failed to list the revisions of pipeline #{pipeline_id}: #{inspect(error)}")
        {:error, error}
    end
  end

  defp write_missing(tenant, set) do
    SQL.query(
      Repo,
      """
      INSERT INTO pipelines_versions
        (version_action_type, version_action_name, tenant_id, version_source_id, changes)
      SELECT 'update', 'update', p.tenant_id, p.id, to_jsonb(p) - $3::text[]
      FROM pipelines p
      WHERE p.tenant_id = $1
        AND p.revision = ($2::jsonb ->> p.id::text)::bigint
        AND NOT #{whole_version_exists("p.id", "p.revision", "$4::text[]")}
      """,
      [tenant, set, @not_versioned, @whole]
    )
  end

  defp unpinnable(tenant, set) do
    SQL.query(
      Repo,
      """
      SELECT p.id::text
      FROM pipelines p
      JOIN jsonb_each_text($2::jsonb) pinned ON pinned.key = p.id::text
      WHERE p.tenant_id = $1
        AND NOT #{whole_version_exists("p.id", "pinned.value::bigint", "$3::text[]")}
      """,
      [tenant, set, @whole]
    )
  end

  defp whole_version_exists(id, revision, keys) do
    """
    EXISTS (
      SELECT 1 FROM pipelines_versions v
      WHERE v.version_source_id = #{id}
        AND v.version_action_type <> 'destroy'
        AND (v.changes ->> 'revision')::bigint = #{revision}
        AND v.changes ?& #{keys}
    )
    """
  end

  defp whole?(%{changes: %{} = changes}), do: Enum.all?(@whole, &Map.has_key?(changes, &1))
  defp whole?(_no_changes), do: false

  @doc """
  When each revision of `pipeline_ids` was saved: `{pipeline_id,
  revision} => DateTime`, from the oldest version naming it (a destroy is
  no save). A revision without a version is left out.
  """
  @spec saved_at(String.t(), [String.t()]) :: %{{String.t(), pos_integer()} => DateTime.t()}
  def saved_at(_tenant_id, []), do: %{}

  def saved_at(tenant_id, pipeline_ids) do
    query =
      Pipeline.Version
      |> Ash.Query.filter(version_source_id in ^pipeline_ids and version_action_type != :destroy)
      |> Ash.Query.select([:version_source_id, :version_inserted_at, :changes])
      |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, versions} ->
        Enum.reduce(versions, %{}, fn version, acc ->
          case version.changes do
            %{"revision" => revision} when is_integer(revision) ->
              Map.put_new(
                acc,
                {to_string(version.version_source_id), revision},
                version.version_inserted_at
              )

            _no_revision ->
              acc
          end
        end)

      {:error, error} ->
        Logger.error("Failed to read when pipeline revisions were saved: #{inspect(error)}")
        %{}
    end
  end

  # The oldest whole version that names the revision, else its oldest: a
  # destroy repeats the last one, and it is no save. The id breaks a tie
  # within one instant, as `DeletedNames` reads them.
  defp version(tenant_id, pipeline_id, revision) do
    query =
      Pipeline.Version
      |> Ash.Query.filter(
        version_source_id == ^pipeline_id and version_action_type != :destroy and
          fragment("(?->>'revision')::bigint = ?", changes, ^revision)
      )
      |> Ash.Query.sort(version_inserted_at: :asc, id: :asc)

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, [oldest | _later] = versions} ->
        {:ok, Enum.find(versions, oldest, &whole?/1)}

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
