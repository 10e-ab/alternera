defmodule Alternera.Mcp.PipelineChangeSet do
  @moduledoc """
  A change to several stored pipelines at once, checked and saved as one:
  the "multi-file edit" an agent needs for a refactor across pipelines
  (`check_pipeline_changes`, `save_pipeline_changes`, and the
  `rename_in_pipelines` and `replace_in_pipelines` tools that build one).

  A change set is a list of changes, each one of:

    * `%{pipeline, text}`: a stored pipeline (name or id) and its whole new
      text, as `get_pipeline_text` gives it;
    * `%{pipeline, text, create: true}`: a new pipeline of that name. A
      Call in another change of the set may name it; it gets its id here,
      so the set is checked and saved with the calls pointing at it;
    * `%{pipeline, delete: true}`: a stored pipeline deleted, and with it
      its tests. Refused while a pipeline that stays calls it.

  Nothing is kept between calls.

  `check/2` reads and checks each text as `check_pipeline_text` does
  (`PipelineTextTools.read_checked/3`), says what each would remove
  (`PipelineText.removals/2`) and which lines change, then runs the
  enabled tests of every changed pipeline and of every pipeline that calls
  one of them, at any depth (`Pipelines.Explore`), on the tenant's
  pipelines with all the changes in place
  (`PipelineTestsText.with_unsaved/2`): a change that is right only with
  another one in the set is tested with it.

  `save/3` checks the same way, refuses when a test fails (unless told to
  save anyway) or a pipeline's draft is open (unless forced, as
  `update_pipeline`), and then writes every pipeline in one transaction
  (`Ash.transact/2`): the new ones first, then the updates, each against
  the `updated_at` it was read at, so a pipeline changed since is refused
  and nothing is saved, then the deletions, once nothing calls them. Their caches are
  cleared and their changes announced once the transaction committed
  (`Pipelines.in_transaction_context/0`).
  """

  require Logger

  alias Alternera.Assistant.IntakeLinks
  alias Alternera.ErrorMessage
  alias Alternera.ExportImport.PipelineText
  alias Alternera.Mcp.DraftGuard
  alias Alternera.Mcp.ErrorLog
  alias Alternera.Mcp.PipelineReplay
  alias Alternera.Mcp.PipelineTestsText
  alias Alternera.Mcp.PipelineTextTools
  alias Alternera.Pipelines
  alias Alternera.Pipelines.Changes.ValidateSections
  alias Alternera.Pipelines.Explore
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Testing.PipelineTestStub

  @diff_cap 60

  @typedoc """
  One change: a pipeline (name or id; the new name of one created), its
  new text (none to delete it) and, optionally, the `updated_at` it was
  read at.
  """
  @type change :: %{
          required(:pipeline) => String.t(),
          optional(:text) => String.t(),
          optional(:create) => boolean(),
          optional(:delete) => boolean(),
          optional(:expected_updated_at) => String.t() | DateTime.t() | nil
        }

  @doc """
  `changes` (maps with string or atom keys) read: each pipeline found,
  each text checked. `{:ok, entries}` or `{:error, message}` naming every
  pipeline whose text is refused.
  """
  @spec read([map()], map()) :: {:ok, [map()]} | {:error, String.t()}
  def read(changes, context) do
    with {:ok, pipelines} <- read_pipelines(context),
         {:ok, changes} <- normalize(changes),
         {:ok, changes} <- new_ids(changes, pipelines) do
      names =
        pipelines
        |> Map.new(&{to_string(&1.id), &1.name})
        |> Map.merge(for(%{op: :create} = c <- changes, into: %{}, do: {c.id, c.pipeline}))

      pending = pending(changes, pipelines)

      changes
      |> Enum.map(&read_one(&1, pipelines, names, pending, context))
      |> collect()
      |> with_pending(pending)
      |> refuse_called_deletions(context)
    end
  end

  defp normalize([]), do: {:error, "Give at least one change: [{pipeline, text}]"}

  defp normalize(changes) when is_list(changes) do
    normalized =
      Enum.map(changes, fn change ->
        %{
          pipeline: field(change, :pipeline) || field(change, :pipeline_id),
          text: field(change, :text),
          expected_updated_at: field(change, :expected_updated_at),
          id: field(change, :id),
          op:
            cond do
              field(change, :delete) == true -> :delete
              field(change, :create) == true -> :create
              true -> :update
            end
        }
      end)

    case Enum.find(normalized, &(not well_formed?(&1))) do
      nil ->
        {:ok, normalized}

      _bad ->
        {:error,
         "Each change needs pipeline (a name or id) and text; create: true with the new " <>
           "pipeline's name and text; or delete: true with the pipeline"}
    end
  end

  defp normalize(_changes), do: {:error, "changes must be a list of {pipeline, text}"}

  defp well_formed?(%{op: :delete, pipeline: pipeline}), do: is_binary(pipeline)

  defp well_formed?(%{pipeline: pipeline, text: text}),
    do: is_binary(pipeline) and String.trim(pipeline) != "" and is_binary(text)

  # A new pipeline's id, given here so that a Call in the set can name it.
  defp new_ids(changes, pipelines) do
    taken = MapSet.new(pipelines, &String.downcase(&1.name || ""))

    Enum.reduce_while(changes, {:ok, []}, fn
      %{op: :create, pipeline: name} = change, {:ok, acc} ->
        name = String.trim(name)

        if MapSet.member?(taken, String.downcase(name)),
          do: {:halt, {:error, "#{name}: a pipeline of that name exists; nothing was saved"}},
          else: {:cont, {:ok, acc ++ [%{change | pipeline: name, id: new_id(change.id)}]}}

      change, {:ok, acc} ->
        {:cont, {:ok, acc ++ [change]}}
    end)
  end

  # A refactor that builds the set (`Mcp.PipelineExtract`) gives the id
  # its other changes and test mocks already point at.
  defp new_id(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> id
      :error -> Ash.UUID.generate()
    end
  end

  defp new_id(_id), do: Ash.UUID.generate()

  defp field(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp field(_other, _key), do: nil

  # `before` and `after` are both rendered here, so the diff and whether
  # the pipeline changes at all ignore how the given text was laid out.
  defp read_one(%{op: :delete} = change, pipelines, names, _pending, _context) do
    case Explore.find_pipeline(pipelines, change.pipeline) do
      {:ok, stored} ->
        {:ok,
         %{
           op: :delete,
           stored: stored,
           fields: %{},
           before: PipelineText.render(Map.from_struct(stored), names),
           after: "",
           warnings: [],
           expected_updated_at: change.expected_updated_at,
           unsaved: nil
         }}

      {:error, message} ->
        {:error, "#{change.pipeline}: #{message}"}
    end
  end

  defp read_one(%{op: :create} = change, _pipelines, names, pending, context) do
    stored = %Pipeline{id: change.id, tenant_id: context.tenant, name: change.pipeline}

    case PipelineTextTools.read_checked(change.text, nil, context, Map.delete(pending, change.id)) do
      {:ok, fields, warnings} ->
        fields = Map.put(fields, "name", change.pipeline)
        later = PipelineText.render(Map.merge(Map.from_struct(stored), given(fields)), names)

        {:ok,
         %{
           op: :create,
           stored: stored,
           fields: fields,
           before: "",
           after: later,
           warnings: warnings ++ needs_test(fields, context),
           expected_updated_at: nil,
           unsaved: PipelineTextTools.unsaved(stored, fields)
         }}

      {:error, message} ->
        {:error, "#{change.pipeline}: #{message}"}
    end
  end

  defp read_one(change, pipelines, names, pending, context) do
    with {:ok, stored} <- Explore.find_pipeline(pipelines, change.pipeline),
         {:ok, fields, warnings} <-
           PipelineTextTools.read_checked(
             change.text,
             to_string(stored.id),
             context,
             Map.delete(pending, to_string(stored.id))
           ) do
      as_stored = Map.from_struct(stored)
      before = PipelineText.render(as_stored, names)
      later = PipelineText.render(Map.merge(as_stored, given(fields)), names)

      {:ok,
       %{
         op: :update,
         stored: stored,
         fields: fields,
         before: before,
         after: later,
         warnings: warnings,
         expected_updated_at: change.expected_updated_at,
         unsaved: PipelineTextTools.unsaved(stored, fields)
       }}
    else
      {:error, message} -> {:error, "#{change.pipeline}: #{message}"}
    end
  end

  defp given(fields) do
    for {key, value} <- fields,
        not is_nil(value),
        into: %{},
        do: {String.to_existing_atom(key), value}
  end

  # The tenant's rule that a new pipeline comes with its tests
  # (`PipelineTextTools.needs_test/2`): a change set saves no tests, so a
  # new public pipeline is refused where the rule refuses, warned about
  # where it warns. A private one takes no request of its own to test.
  defp needs_test(%{"private" => true}, _context), do: []

  defp needs_test(_fields, context) do
    case PipelineTextTools.needs_test(context.tenant, :create_pipeline) do
      {:refuse, message} -> ["REFUSE " <> message]
      needs_test -> PipelineTextTools.warning(needs_test)
    end
  end

  # Each changed pipeline as it will be, for the save check of the
  # others: a caller passes the input its callee is renamed to declare
  # in the same set, or calls one the set creates
  # (`ValidateSections.pending_key/0`).
  defp pending(changes, pipelines) do
    names =
      pipelines
      |> Map.new(&{&1.name, to_string(&1.id)})
      |> Map.merge(for(%{op: :create} = c <- changes, into: %{}, do: {c.pipeline, c.id}))

    for change <- changes,
        change.op != :delete,
        {:ok, id, stored} <- [pending_target(change, pipelines)],
        {:ok, fields} <- [PipelineText.parse(change.text, names)],
        into: %{} do
      {id,
       %{
         name: if(change.op == :create, do: change.pipeline, else: fields["name"] || stored.name),
         parameters: fields["parameters"] || (stored && stored.parameters) || []
       }}
    end
  end

  defp pending_target(%{op: :create, id: id}, _pipelines), do: {:ok, id, nil}

  defp pending_target(change, pipelines) do
    case Explore.find_pipeline(pipelines, change.pipeline) do
      {:ok, stored} -> {:ok, to_string(stored.id), stored}
      error -> error
    end
  end

  defp with_pending({:ok, entries}, pending),
    do:
      {:ok,
       Enum.map(entries, &Map.put(&1, :pending, Map.delete(pending, to_string(&1.stored.id))))}

  defp with_pending(error, _pending), do: error

  defp collect(results) do
    case for({:error, message} <- results, do: message) do
      [] ->
        entries = for {:ok, entry} <- results, do: entry
        ids = Enum.map(entries, &to_string(&1.stored.id))

        refused =
          for entry <- entries,
              "REFUSE " <> message <- entry.warnings,
              do: "#{entry.stored.name}: #{message}"

        cond do
          length(Enum.uniq(ids)) != length(ids) ->
            {:error, "A pipeline appears twice in the changes: give each one change"}

          refused != [] ->
            {:error, Enum.join(refused, "\n\n") <> "\nNothing was saved."}

          true ->
            {:ok, entries}
        end

      errors ->
        {:error, Enum.join(errors, "\n\n")}
    end
  end

  # A pipeline deleted while one that stays still calls it.
  defp refuse_called_deletions({:ok, entries}, context) do
    deleted = for %{op: :delete} = entry <- entries, do: to_string(entry.stored.id)

    if deleted == [] do
      {:ok, entries}
    else
      # The deleted pipelines stay in the graph, so a call by name still
      # finds them; only their own calls are left out below.
      unsaved = for entry <- entries, entry.unsaved != nil, do: entry.unsaved
      after_set = PipelineTestsText.with_unsaved(context.tenant, unsaved)
      graph = Explore.call_graph(after_set)

      names =
        after_set
        |> Map.new(&{to_string(&1.id), &1.name})
        |> Map.merge(Map.new(entries, &{to_string(&1.stored.id), &1.stored.name}))

      problems =
        for id <- deleted,
            callers = Map.get(graph.callers, id, []) -- deleted,
            callers != [],
            do:
              "#{names[id]} is still called by #{Enum.map_join(callers, ", ", &(names[&1] || &1))}"

      if problems == [],
        do: {:ok, entries},
        else:
          {:error,
           Enum.join(problems, "\n") <>
             "\nChange each caller in the same set so that it no longer calls it; nothing was saved."}
    end
  end

  defp refuse_called_deletions(error, _context), do: error

  # The tenant's pipelines as the set leaves them.
  defp pipelines_after(entries, context) do
    unsaved = for entry <- entries, entry.unsaved != nil, do: entry.unsaved
    removed = for %{op: :delete} = entry <- entries, do: to_string(entry.stored.id)
    PipelineTestsText.with_unsaved(context.tenant, unsaved, removed)
  end

  @doc """
  The check of `changes`: each pipeline's warnings, what it would remove
  and its changed lines, and the tests of the changed pipelines and their
  callers run on all the changes. `{:ok, result}` or `{:error, message}`.
  With `replay: count`, `replay` lists each changed pipeline run as stored
  and as changed on the last `count` exchanges it ran on
  (`Mcp.PipelineReplay`).
  """
  @spec check([map()], map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def check(changes, context, opts \\ []) do
    with {:ok, entries} <- read_set(changes, context, opts),
         {:ok, tested} <- run_tests(entries, context, opts) do
      {:ok,
       entries |> result(tested) |> put_unless_empty(:replay, replay(entries, context, opts))}
    end
  end

  # A set of mock changes alone (a lint fix deleting mocks) has no
  # pipeline to read.
  defp read_set([], _context, opts) do
    case stub_ops(opts) do
      %{updates: [], deletes: []} -> normalize([])
      _mocks -> {:ok, []}
    end
  end

  defp read_set(changes, context, _opts), do: read(changes, context)

  # With `:replay` (a count), each changed pipeline run as stored and as
  # changed on the exchanges it last ran on (`Mcp.PipelineReplay`).
  defp replay(entries, context, opts) do
    case Keyword.get(opts, :replay) do
      count when is_integer(count) and count > 0 ->
        for %{op: :update} = entry <- changed(entries),
            do: PipelineReplay.compare(entry.stored, given(entry.fields), count, context)

      _none ->
        []
    end
  end

  @doc """
  `check/2`, then every changed pipeline saved in one transaction.
  Options: `:allow_failing_tests` (save although a test fails), `:force`
  (save although a draft of one of them is open), and, for both, the test
  mocks the change takes along, run so in the check and saved in the same
  transaction: `:stub_updates`, `[%{stub, attrs}]` (a step renamed, or
  moved to another pipeline: `step_id`, `pipeline_id`), `:stub_renames`,
  `[%{stub, step_id}]`, the same for a rename, and `:stub_deletes`, the
  mocks of a call that is gone. `:also`, a function of no arguments that
  writes something else in the same transaction (an API definition the
  drift fixes change), runs after the pipelines and the mocks and returns
  `{:ok, value}`, kept as the result's `also`, or `{:error, message}`,
  which rolls everything back and is the error returned. What it writes
  must not announce itself before the commit: its caller does that once
  `save/3` returned.
  """
  @spec save([map()], map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def save(changes, context, opts \\ []) do
    with {:ok, entries} <- read_set(changes, context, opts),
         {:ok, tested} <- run_tests(entries, context, opts),
         :ok <- tests_allow(tested, opts),
         :ok <- drafts_allow(entries, context, opts),
         {:ok, saved, also} <-
           write(changed(entries), stub_ops(opts), context, Keyword.get(opts, :also)) do
      {:ok,
       entries
       |> result(tested)
       |> Map.drop([:valid])
       |> Map.merge(%{
         saved: true,
         pipelines_saved: saved,
         undo: undo(changed(entries), saved, stub_ops(opts))
       })
       |> then(&if(also == nil, do: &1, else: Map.put(&1, :also, also)))}
    end
  end

  # What restores the pipelines as they were (`Mcp.PipelineUndo`): each
  # one's revision before and after this save (nil before for one created,
  # nil after for one deleted), and the mocks it changed as they were.
  defp undo(entries, saved, stub_ops) do
    after_rev = Map.new(saved, &{to_string(&1.pipeline_id), &1[:revision]})

    %{
      pipelines:
        Enum.map(entries, fn entry ->
          id = to_string(entry.stored.id)

          %{
            pipeline_id: id,
            revision: if(entry.op == :create, do: nil, else: entry.stored.revision),
            saved_revision: Map.get(after_rev, id)
          }
        end),
      # Each mock as it was, and what this save left it (`saved`), so an
      # undo leaves alone a mock changed again since.
      mocks:
        for %{stub: stub, attrs: attrs} <- stub_ops.updates do
          stub
          |> Map.take(Map.keys(attrs))
          |> Map.put(:id, stub.id)
          |> Map.new(fn {key, value} -> {key, string_or_nil(value)} end)
          |> Map.put(:saved, Map.new(attrs, fn {key, value} -> {key, string_or_nil(value)} end))
        end
    }
    |> then(fn undo ->
      if stub_ops.deletes == [],
        do: undo,
        else: Map.put(undo, :mocks_not_restored, length(stub_ops.deletes))
    end)
  end

  defp string_or_nil(nil), do: nil
  defp string_or_nil(value), do: to_string(value)

  # -- tests ------------------------------------------------------------------------

  defp run_tests(entries, context, opts) do
    pipelines = pipelines_after(entries, context)
    graph = Explore.call_graph(pipelines)
    deleted = for %{op: :delete} = entry <- entries, do: to_string(entry.stored.id)

    ids =
      entries
      |> Enum.reject(&(&1.op == :delete))
      |> Enum.flat_map(fn entry ->
        id = to_string(entry.stored.id)
        [id | Explore.all_callers(graph, id)]
      end)
      |> Enum.uniq()
      |> Kernel.--(deleted)

    adjust = stub_adjust(stub_ops(opts))

    case PipelineTestsText.run_tests_of(ids, pipelines, context, adjust) do
      {:ok, run} ->
        {:ok, run}

      # A reader who may check texts but not run tests.
      {:error, %Ash.Error.Forbidden{} = error} ->
        Logger.info("pipeline change set: the caller may not run tests: #{inspect(error)}")
        {:ok, nil}

      {:error, message} when is_binary(message) ->
        {:error, message <> "; nothing was saved."}

      {:error, error} ->
        ErrorLog.log("run the tests of a pipeline change set", error)
        {:error, "The tests could not run: #{inspect(error)}; nothing was saved."}
    end
  end

  # The mock changes, renames as updates of `step_id`.
  defp stub_ops(opts) do
    renames =
      for %{stub: stub, step_id: step_id} <- Keyword.get(opts, :stub_renames, []),
          do: %{stub: stub, attrs: %{step_id: step_id}}

    %{
      updates: renames ++ Keyword.get(opts, :stub_updates, []),
      deletes: Keyword.get(opts, :stub_deletes, [])
    }
  end

  defp stub_adjust(%{updates: [], deletes: []}), do: & &1

  defp stub_adjust(%{updates: updates, deletes: deletes}) do
    attrs = Map.new(updates, &{&1.stub.id, &1.attrs})
    gone = MapSet.new(deletes, & &1.id)

    fn test ->
      Map.update(test, :stubs, [], fn stubs ->
        stubs
        |> List.wrap()
        |> Enum.reject(&MapSet.member?(gone, &1.id))
        |> Enum.map(fn stub ->
          case Map.fetch(attrs, stub.id) do
            {:ok, changes} -> struct(stub, changes)
            :error -> stub
          end
        end)
      end)
    end
  end

  defp tests_allow(nil, _opts), do: :ok
  defp tests_allow(%{passed: true}, _opts), do: :ok

  defp tests_allow(%{results: results}, opts) do
    if Keyword.get(opts, :allow_failing_tests, false) do
      :ok
    else
      {:error,
       "Tests fail with these changes; nothing was saved (allow_failing_tests: true saves " <>
         "anyway):\n" <> Enum.map_join(failing(results), "\n", &failing_line/1)}
    end
  end

  defp failing(results), do: Enum.reject(results, &(&1.outcome == :passed))

  defp failing_line(%{name: name, pipeline: pipeline, outcome: outcome} = result) do
    reasons =
      result
      |> Map.get(:failures, [])
      |> Enum.map(&(Map.get(&1, :reason) || Map.get(&1, :type)))
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join("; ", &to_string/1)

    reason = Map.get(result, :reason)
    detail = [reasons, reason] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("; ")
    "- #{name} (#{pipeline}): #{outcome}" <> if(detail == "", do: "", else: ": #{detail}")
  end

  # -- drafts and the save ------------------------------------------------------------

  defp drafts_allow(entries, context, opts) do
    force? = Keyword.get(opts, :force, false)

    entries
    |> changed()
    |> Enum.reject(&(&1.op == :create))
    |> Enum.map(
      &DraftGuard.check(context.tenant, :pipeline, &1.stored.id, force?, Map.get(context, :actor))
    )
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  defp changed(entries), do: Enum.filter(entries, &(&1.before != &1.after))

  defp write([], %{updates: [], deletes: []}, _context, nil), do: {:ok, [], nil}

  defp write(entries, stub_ops, context, also) do
    actor = Map.get(context, :actor)
    # New pipelines first, so the updates may call them; deletions last,
    # once the updates no longer call them.
    entries = Enum.sort_by(entries, &%{create: 0, update: 1, delete: 2}[&1.op])

    with {:ok, changesets} <- changesets(entries, context) do
      [Pipeline, PipelineTestStub]
      |> Ash.transact(fn ->
        changesets
        |> Enum.reduce_while({:ok, []}, fn {entry, changeset}, {:ok, acc} ->
          case run_changeset(entry.op, changeset) do
            {:ok, written} ->
              {:cont, {:ok, [{entry, written, changeset} | acc]}}

            {:error, error} ->
              Logger.warning(
                "pipeline change set: #{entry.stored.name} not saved: #{inspect(error)}"
              )

              {:halt, {:error, {entry.stored.name, error}}}
          end
        end)
        |> then(&write_stubs(&1, stub_ops, context))
        |> then(&write_also(&1, also))
        # `Ash.transact/2` wraps what the function returns in `{:ok, _}`
        # and rolls back on `{:error, _}`.
        |> case do
          {:ok, written} -> written
          error -> error
        end
      end)
      |> case do
        {:ok, {written, also_value}} ->
          written = Enum.reverse(written)
          Enum.each(written, &committed(&1, actor))
          {:ok, Enum.map(written, &saved_row/1), also_value}

        {:error, {:also, message}} ->
          {:error, message}

        {:error, {name, error}} ->
          {:error,
           "#{name} could not be saved, so nothing was: " <>
             (DraftGuard.stale_message(error, "pipeline") || inspect(error))}

        {:error, error} ->
          ErrorLog.log("save a pipeline change set", error)
          {:error, "The changes could not be saved: #{ErrorMessage.detailed(error)}"}
      end
    end
  end

  defp committed({entry, record, changeset}, actor) do
    Pipelines.announce_committed(changeset, record, actor)

    # A pipeline the assistant created joins the Result of the intake its
    # conversation works on (`Assistant.IntakeLinks`).
    if entry.op == :create, do: IntakeLinks.link_created(actor, :pipeline, record.id)
  end

  defp run_changeset(:create, changeset), do: Ash.create(changeset)
  defp run_changeset(:update, changeset), do: Ash.update(changeset)
  defp run_changeset(:delete, changeset), do: Ash.destroy(changeset, return_destroyed?: true)

  defp saved_row({%{op: :delete}, record, _changeset}),
    do: %{pipeline: record.name, pipeline_id: record.id, deleted: true}

  defp saved_row({entry, record, _changeset}) do
    %{
      pipeline: record.name,
      pipeline_id: record.id,
      updated_at: record.updated_at,
      revision: record.revision
    }
    |> then(&if(entry.op == :create, do: Map.put(&1, :created, true), else: &1))
  end

  defp write_stubs({:ok, written}, %{updates: updates, deletes: deletes}, context) do
    updated =
      Enum.reduce_while(updates, :ok, fn %{stub: stub, attrs: attrs}, :ok ->
        # As the caller: the stub's own policy (tenant admin or developer)
        # holds for mocks a change set moves, whatever named them.
        case Ash.update(stub, attrs,
               action: :edit,
               actor: Map.get(context, :actor),
               tenant: context.tenant
             ) do
          {:ok, _stub} ->
            {:cont, :ok}

          {:error, error} ->
            Logger.warning("pipeline change set: mock #{stub.id} not changed: #{inspect(error)}")
            {:halt, {:error, {"a test mock", error}}}
        end
      end)

    with :ok <- updated,
         :ok <- delete_stubs(deletes, context),
         do: {:ok, written}
  end

  defp write_stubs(error, _stub_ops, _context), do: error

  defp write_also({:ok, written}, nil), do: {:ok, {written, nil}}

  defp write_also({:ok, written}, also) do
    case also.() do
      {:ok, value} ->
        {:ok, {written, value}}

      {:error, message} ->
        Logger.warning(
          "pipeline change set: rolled back, the write saved with it failed: #{message}"
        )

        {:error, {:also, message}}
    end
  end

  defp write_also(error, _also), do: error

  defp delete_stubs(stubs, context) do
    Enum.reduce_while(stubs, :ok, fn stub, :ok ->
      case Ash.destroy(stub, actor: Map.get(context, :actor), tenant: context.tenant) do
        :ok ->
          {:cont, :ok}

        {:error, error} ->
          Logger.warning("pipeline change set: mock #{stub.id} not deleted: #{inspect(error)}")
          {:halt, {:error, {"a test mock", error}}}
      end
    end)
  end

  defp changesets(entries, context) do
    actor = Map.get(context, :actor)

    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      case changeset(entry, actor, context) do
        {:ok, changeset} -> {:cont, {:ok, acc ++ [{entry, changeset}]}}
        {:error, message} -> {:halt, {:error, "#{entry.stored.name}: #{message}"}}
      end
    end)
  end

  defp changeset(%{op: :create} = entry, actor, context) do
    attrs =
      entry.fields
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.put("tenant_id", context.tenant)

    {:ok,
     Pipeline
     |> Ash.Changeset.for_create(:create, attrs,
       actor: actor,
       tenant: context.tenant,
       context: write_context(entry)
     )
     |> Ash.Changeset.force_change_attribute(:id, entry.stored.id)}
  end

  defp changeset(%{op: :delete} = entry, actor, context) do
    {:ok,
     Ash.Changeset.for_destroy(entry.stored, :destroy, %{},
       actor: actor,
       tenant: context.tenant,
       context: Pipelines.in_transaction_context()
     )}
  end

  defp changeset(entry, actor, _context) do
    case DraftGuard.parse_expected_updated_at(
           stamp(entry.expected_updated_at),
           "save_pipeline_changes"
         ) do
      {:ok, expected} ->
        attrs =
          entry.fields
          |> Map.reject(fn {_key, value} -> is_nil(value) end)
          |> Map.put("expected_updated_at", expected || entry.stored.updated_at)

        {:ok,
         Ash.Changeset.for_update(entry.stored, :update, attrs,
           actor: actor,
           context: write_context(entry)
         )}

      {:error, message} ->
        {:error, message}
    end
  end

  defp write_context(entry),
    do: Map.put(Pipelines.in_transaction_context(), ValidateSections.pending_key(), entry.pending)

  defp stamp(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp stamp(other), do: other

  # -- the answer ---------------------------------------------------------------------

  defp result(entries, tested) do
    pipelines =
      Enum.map(entries, &result_row/1)

    %{valid: true, pipelines: pipelines}
    |> Map.merge(tests_part(tested))
  end

  defp result_row(%{op: :delete} = entry),
    do: %{
      pipeline: entry.stored.name,
      pipeline_id: entry.stored.id,
      updated_at: entry.stored.updated_at,
      action: "delete",
      changed: true
    }

  defp result_row(%{op: :create} = entry),
    do:
      %{
        pipeline: entry.stored.name,
        pipeline_id: entry.stored.id,
        action: "create",
        changed: true,
        diff: diff("", entry.after)
      }
      |> put_unless_empty(:warnings, entry.warnings)

  defp result_row(entry) do
    %{
      pipeline: entry.stored.name,
      pipeline_id: entry.stored.id,
      updated_at: entry.stored.updated_at,
      changed: entry.before != entry.after,
      diff: diff(entry.before, entry.after)
    }
    |> put_unless_empty(:removes, PipelineText.removals(entry.stored, entry.fields))
    |> put_unless_empty(:warnings, entry.warnings)
  end

  defp tests_part(nil), do: %{}

  defp tests_part(%{passed: passed, results: results}) do
    %{
      tests_passed: passed,
      tests_run: length(results),
      tested_pipelines: results |> Enum.map(& &1.pipeline) |> Enum.uniq() |> Enum.sort()
    }
    |> put_unless_empty(:failing_tests, failing(results))
  end

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)

  @doc """
  The lines that differ between `before` and `later`, each `"- line"` or
  `"+ line"`, at most #{@diff_cap}, with `"…"` when there are more.
  """
  @spec diff(String.t(), String.t()) :: [String.t()]
  def diff(before, later) do
    lines =
      before
      |> String.split("\n")
      |> List.myers_difference(String.split(later, "\n"))
      |> Enum.flat_map(fn
        {:eq, _lines} -> []
        {:del, lines} -> Enum.map(lines, &("- " <> &1))
        {:ins, lines} -> Enum.map(lines, &("+ " <> &1))
      end)

    if length(lines) > @diff_cap,
      do: Enum.take(lines, @diff_cap) ++ ["… #{length(lines) - @diff_cap} more lines"],
      else: lines
  end

  defp read_pipelines(context) do
    Pipeline
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines for a change set", error)
        {:error, "Could not read the pipelines"}
    end
  end
end
