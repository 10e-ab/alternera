defmodule AlterneraProxy.Mcp.PipelineUndo do
  @moduledoc """
  The change set that undoes a saved one (`save_pipeline_changes` with
  `undo`, previewed by `check_pipeline_changes` with `undo`).

  A save of a change set returns its `undo` (`Mcp.PipelineChangeSet`):
  each pipeline's revision before and after the save, and the test mocks
  it changed as they were. Nothing else is kept: every save of a pipeline
  leaves a version holding its whole definition at its revision, deleted
  pipelines included (`Pipelines.Revisions`), so the pipelines are read
  back from there:

    * a pipeline the save changed gets its earlier revision's text back;
    * one it created is deleted;
    * one it deleted is created again with its old id, so the Call steps
      that named it reach it again; its tests went with it and do not
      come back;
    * the mocks it moved or renamed get their old step and pipeline back;
      mocks it deleted do not come back (`mocks_not_restored` says how
      many).

  A pipeline saved again since (its revision is not the one the save
  left), or a mock changed again since (its step or pipeline is not the
  one the save left, `saved`), is refused, saying which, so an undo never
  overwrites later work. A revision that is not a whole number or null is
  refused, never read as "created by the save".
  The set is checked and tested as any other before it is saved.
  """

  require Ash.Query

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Revisions
  alias AlterneraProxy.Testing.PipelineTestStub

  @doc """
  The change set restoring what `undo` names: `{:ok, %{changes,
  stub_updates, notes}}` or `{:error, message}`.
  """
  @spec plan(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def plan(undo, context) when is_map(undo) do
    with {:ok, entries} <- entries(undo),
         {:ok, pipelines} <- read_pipelines(context),
         names = Map.new(pipelines, &{to_string(&1.id), &1.name}),
         {:ok, changes} <- changes(entries, pipelines, names, context),
         {:ok, stub_updates, missing} <- mocks(field(undo, :mocks), context) do
      {:ok,
       %{
         changes: changes,
         stub_updates: stub_updates,
         notes: notes(changes, missing, field(undo, :mocks_not_restored))
       }}
    end
  end

  def plan(_undo, _context),
    do: {:error, "Give undo as an earlier save_pipeline_changes returned it"}

  defp entries(undo) do
    case field(undo, :pipelines) do
      [_ | _] = list ->
        list
        |> Enum.map(&entry/1)
        |> then(fn results ->
          case for({:error, message} <- results, do: message) do
            [] -> results |> Enum.map(&elem(&1, 1)) |> distinct()
            errors -> {:error, Enum.join(errors, "\n") <> "\nNothing was undone."}
          end
        end)

      _none ->
        {:error, "undo names no pipelines: give it as save_pipeline_changes returned it"}
    end
  end

  defp entry(entry) when is_map(entry) do
    with {:ok, id} <- pipeline_id(to_string(field(entry, :pipeline_id))),
         {:ok, revision} <- revision(id, :revision, field(entry, :revision)),
         {:ok, saved} <- revision(id, :saved_revision, field(entry, :saved_revision)) do
      {:ok, %{id: id, revision: revision, saved_revision: saved}}
    end
  end

  defp entry(other), do: {:error, "Not an undo entry: #{inspect(other)}"}

  defp pipeline_id(id) do
    case Ecto.UUID.cast(id) do
      # The cast id, lower case as the stored ids are compared.
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        {:error, "Each undo entry needs the pipeline_id the save returned, not #{inspect(id)}"}
    end
  end

  # One entry per pipeline, and none with neither revision: a save leaves
  # a pipeline it changed or created with a revision, so both null is not
  # an entry it wrote (it would read as created, and plan a delete).
  defp distinct(entries) do
    dupes = entries |> Enum.frequencies_by(& &1.id) |> Enum.filter(&(elem(&1, 1) > 1))
    neither = Enum.filter(entries, &(is_nil(&1.revision) and is_nil(&1.saved_revision)))

    cond do
      dupes != [] ->
        {:error,
         "undo names a pipeline more than once: #{Enum.map_join(dupes, ", ", &elem(&1, 0))}. " <>
           "Nothing was undone."}

      neither != [] ->
        {:error,
         "#{Enum.map_join(neither, ", ", & &1.id)}: revision and saved_revision are both null. " <>
           "Nothing was undone."}

      true ->
        {:ok, entries}
    end
  end

  # A revision is a whole number, or null (absent) for a pipeline the save
  # created (`revision`) or deleted (`saved_revision`). Anything else is
  # refused rather than read as null, which would delete or recreate the
  # pipeline.
  defp revision(_id, _key, nil), do: {:ok, nil}
  defp revision(_id, _key, value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp revision(id, key, value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number >= 0 -> {:ok, number}
      _other -> bad_revision(id, key, value)
    end
  end

  defp revision(id, key, value), do: bad_revision(id, key, value)

  defp bad_revision(id, key, value),
    do: {:error, "#{id}: #{key} must be a whole number or null, not #{inspect(value)}"}

  defp changes(entries, pipelines, names, context) do
    by_id = Map.new(pipelines, &{to_string(&1.id), &1})

    entries
    |> Enum.map(&change(&1, Map.get(by_id, &1.id), names, context))
    |> then(fn results ->
      case for({:error, message} <- results, do: message) do
        [] -> {:ok, for({:ok, change} <- results, do: change)}
        errors -> {:error, Enum.join(errors, "\n") <> "\nNothing was undone."}
      end
    end)
  end

  # Created by the save: deleted again, unless saved since.
  defp change(%{revision: nil} = entry, current, _names, _context) do
    case current do
      nil ->
        {:error, "#{entry.id}: the pipeline the save created is gone already"}

      current ->
        with :ok <- unchanged(entry, current), do: {:ok, %{pipeline: entry.id, delete: true}}
    end
  end

  # Deleted by the save: created again with its id.
  defp change(%{saved_revision: nil} = entry, nil, names, context) do
    with {:ok, old} <- at_revision(entry, context) do
      {:ok,
       %{
         pipeline: old.name,
         id: entry.id,
         create: true,
         text: PipelineText.render(Map.from_struct(old), names)
       }}
    end
  end

  defp change(%{saved_revision: nil} = entry, _current, _names, _context),
    do: {:error, "#{entry.id}: the pipeline the save deleted exists again"}

  # Changed by the save: its earlier revision back.
  defp change(entry, nil, _names, _context),
    do: {:error, "#{entry.id}: the pipeline was deleted since"}

  defp change(entry, current, names, context) do
    with :ok <- unchanged(entry, current),
         {:ok, old} <- at_revision(entry, context) do
      {:ok,
       %{
         pipeline: entry.id,
         text: PipelineText.render(Map.from_struct(old), names),
         expected_updated_at: current.updated_at
       }}
    end
  end

  defp unchanged(%{saved_revision: saved}, current) do
    if current.revision == saved,
      do: :ok,
      else:
        {:error,
         "#{current.name} was saved again since (revision #{current.revision}, the change " <>
           "left #{saved}); undo would overwrite that"}
  end

  defp at_revision(entry, context) do
    case Revisions.fetch_whole(context.tenant, entry.id, entry.revision) do
      {:ok, pipeline, _saved_at} ->
        {:ok, pipeline}

      {:error, reason} when reason in [:not_found, :partial] ->
        {:error, "#{entry.id}: revision #{entry.revision} is not kept whole (#{reason})"}

      {:error, error} ->
        ErrorLog.log("read pipeline #{entry.id} at revision #{entry.revision}", error)
        {:error, "#{entry.id}: revision #{entry.revision} could not be read"}
    end
  end

  defp mocks(nil, _context), do: {:ok, [], 0}
  defp mocks([], _context), do: {:ok, [], 0}

  defp mocks(mocks, context) when is_list(mocks) do
    ids = Enum.map(mocks, &mock_id/1)

    cond do
      not Enum.all?(mocks, &valid_mock?/1) ->
        {:error,
         "undo.mocks: each entry must be a mock as the save returned it, with its id and saved"}

      length(Enum.uniq(ids)) < length(ids) ->
        {:error, "undo.mocks names a mock more than once. Nothing was undone."}

      true ->
        read_mocks(mocks, ids, context)
    end
  end

  defp mocks(other, _context),
    do: {:error, "undo.mocks must be a list as the save returned it, not #{inspect(other)}"}

  # A mock entry as the save wrote it: its id, and in `saved` what the
  # save left each field it restores (`step_id`, `pipeline_id`), so the
  # changed-since check covers every field the undo writes.
  defp valid_mock?(mock) do
    saved = mock_id(mock) && field(mock, :saved)

    is_map(saved) and
      Enum.all?([:step_id, :pipeline_id], fn key ->
        not has?(mock, key) or has?(saved, key)
      end) and Enum.any?([:step_id, :pipeline_id], &has?(mock, &1))
  end

  defp has?(map, key), do: Map.has_key?(map, key) or Map.has_key?(map, to_string(key))

  # The mock's id as the stored ids are written (lower case), nil when
  # it is not one.
  defp mock_id(mock) when is_map(mock) do
    case Ecto.UUID.cast(to_string(field(mock, :id))) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  defp mock_id(_mock), do: nil

  defp read_mocks(mocks, ids, context) do
    PipelineTestStub
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, stubs} ->
        by_id = Map.new(stubs, &{to_string(&1.id), &1})

        updates =
          for mock <- mocks, stub = by_id[mock_id(mock)], stub != nil do
            attrs =
              for key <- [:step_id, :pipeline_id],
                  Map.has_key?(mock, key) or Map.has_key?(mock, to_string(key)),
                  into: %{},
                  do: {key, field(mock, key)}

            %{stub: stub, attrs: attrs, saved: field(mock, :saved)}
          end

        case Enum.reject(updates, &mock_unchanged?/1) do
          [] ->
            {:ok, Enum.map(updates, &Map.delete(&1, :saved)), length(mocks) - length(updates)}

          moved ->
            {:error,
             "Test mocks changed again since the save (undo would overwrite that): " <>
               Enum.map_join(moved, ", ", &to_string(&1.stub.id)) <> ". Nothing was undone."}
        end

      {:error, error} ->
        ErrorLog.log("read the test mocks to undo", error)
        {:error, "The test mocks could not be read"}
    end
  end

  # The mock is as the save left it.
  defp mock_unchanged?(%{stub: stub, saved: saved}) do
    Enum.all?([:step_id, :pipeline_id], fn key ->
      not (Map.has_key?(saved, key) or Map.has_key?(saved, to_string(key))) or
        string_or_nil(Map.get(stub, key)) == string_or_nil(field(saved, key))
    end)
  end

  defp string_or_nil(nil), do: nil
  defp string_or_nil(value), do: to_string(value)

  defp notes(changes, missing, not_restored) do
    Enum.concat([
      if(Enum.any?(changes, &(&1[:create] == true)),
        do: ["Pipelines the change deleted come back with their ids; their tests do not."],
        else: []
      ),
      if(missing > 0,
        do: ["#{missing} test mocks the change moved or renamed are gone since."],
        else: []
      ),
      if(is_integer(not_restored) and not_restored > 0,
        do: ["#{not_restored} test mocks the change deleted do not come back."],
        else: []
      )
    ])
  end

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp field(_other, _key), do: nil

  defp read_pipelines(context) do
    case Ash.read(Pipeline, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines to undo a change", error)
        {:error, "Could not read the pipelines"}
    end
  end
end
