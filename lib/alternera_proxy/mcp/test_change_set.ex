defmodule AlterneraProxy.Mcp.TestChangeSet do
  @moduledoc """
  A change to several mocks and spies at once, checked and saved as one
  (`check_test_changes`, `save_test_changes`, and the `rename_in_tests`,
  `replace_in_tests` and `lint_tests` fixes that build one): the tests'
  counterpart of `Mcp.PipelineChangeSet`.

  A change set is a list of changes, each one of:

    * `%{test, text}`: a stored test (id, or a name only one test has) and
      its whole new text, the YAML `get_test` with `as_text: true` gives
      (`Testing.TestText`);
    * `%{text, create: true}`: a new test from its text;
    * `%{test, delete: true}`: a stored test deleted.

  A text is read as the test editor's Text layout reads it: a value that
  still reads as the masked value shown keeps the stored one
  (`TestText.merge/3`), and the save refuses the mask token written as a new
  value (`Changes.RestoreMaskedWrites`). Each test is checked with the
  resource's own validations (`TestText.check/3`), so a set with a test the
  save would refuse is refused before anything is written, naming it.

  The refactor tools build a set of documents rather than texts
  (`entries_for_docs/3`); both end as the same entries, checked and written
  the same way.

  `save/3` writes the set in one transaction (`Ash.transact/2`): creates,
  then updates, each against the `updated_at` it was read at (a test
  changed since is refused, and nothing is saved), then deletions. Open
  drafts refuse it unless `force` (`DraftGuard`). The tests' matcher is
  refreshed once, after the transaction (`matcher_refresh: :deferred`), and
  the compiled tests' enabled overlay is set from what was committed.

  A test whose body is kept in a file is changed only in a set of its own:
  the write releases the old file as it runs, inside the transaction, and a
  later change of the set failing would roll back the row but not the file.

  Each save returns an `undo` (`Mcp.TestChangePlans.undo/2`): each test's
  version before and after it (`Testing.TestVersions`). Nothing else is
  kept.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Mcp.DraftGuard
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Testing.Explore
  alias AlterneraProxy.Testing.Test
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.Testing.TestMatcher
  alias AlterneraProxy.Testing.TestsRuntime
  alias AlterneraProxy.Testing.TestText

  @diff_cap 60

  # ── reading the set ───────────────────────────────────────────────────

  @doc """
  `changes` (maps with string or atom keys) read against the tenant's tests:
  `{:ok, entries}`, or `{:error, message}` naming every change refused.
  """
  @spec read([map()], map()) :: {:ok, [map()]} | {:error, String.t()}
  def read(changes, context) do
    with {:ok, changes} <- normalize(changes),
         {:ok, tests} <- read_tests(context) do
      scope = scope(context)

      changes
      |> Enum.map(&read_one(&1, tests, scope, context))
      |> collect()
    end
  end

  @doc """
  Entries from documents a refactor built: `docs` is a list of
  `{:update, stored, doc}`, `{:create, id, doc}` or `{:delete, stored}`.
  """
  @spec entries_for_docs([tuple()], map()) :: {:ok, [map()]} | {:error, String.t()}
  def entries_for_docs(docs, context) do
    scope = scope(context)

    docs
    |> Enum.map(fn
      {:update, stored, doc} -> update_entry(stored, doc, nil, scope, context)
      {:create, id, doc} -> create_entry(id, doc, scope, context)
      {:delete, stored} -> {:ok, delete_entry(stored, nil, scope)}
    end)
    |> collect()
  end

  defp normalize([]), do: {:error, "Give at least one change: [{test, text}]"}

  defp normalize(changes) when is_list(changes) do
    normalized =
      Enum.map(changes, fn change ->
        %{
          test: field(change, :test) || field(change, :test_id),
          text: field(change, :text),
          expected_updated_at: field(change, :expected_updated_at),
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
         "Each change needs test (an id or name) and text; create: true with the new " <>
           "test's text; or delete: true with the test"}
    end
  end

  defp normalize(_changes), do: {:error, "changes must be a list of {test, text}"}

  defp well_formed?(%{op: :delete, test: test}), do: is_binary(test)
  defp well_formed?(%{op: :create, text: text}), do: is_binary(text)
  defp well_formed?(%{test: test, text: text}), do: is_binary(test) and is_binary(text)

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp field(_other, _key), do: nil

  defp read_one(%{op: :delete} = change, tests, scope, _context) do
    case Explore.find_test(tests, change.test) do
      {:ok, stored} -> {:ok, delete_entry(stored, change.expected_updated_at, scope)}
      {:error, message} -> {:error, "#{change.test}: #{message}"}
    end
  end

  defp read_one(%{op: :create} = change, _tests, scope, context) do
    base = TestDocument.new()

    with {:ok, fields} <- parse(change.text, "the new test") do
      create_entry(nil, TestText.merge(fields, base, base), scope, context)
    end
  end

  defp read_one(change, tests, scope, context) do
    with {:ok, stored} <- named(tests, change.test),
         {:ok, fields} <- parse(change.text, Explore.label(stored)) do
      real = TestDocument.from_stored(stored)
      doc = TestText.merge(fields, real, Explore.display(stored, scope))
      update_entry(stored, doc, change.expected_updated_at, scope, context)
    end
  end

  defp named(tests, ref) do
    case Explore.find_test(tests, ref) do
      {:ok, stored} -> {:ok, stored}
      {:error, message} -> {:error, "#{ref}: #{message}"}
    end
  end

  defp parse(text, label) do
    case TestText.parse(text) do
      {:ok, fields} ->
        {:ok, fields}

      {:error, diagnostics} ->
        {:error,
         "#{label}: the text does not read: " <>
           Enum.map_join(diagnostics, "; ", &"line #{&1.line}: #{&1.message}")}
    end
  end

  defp delete_entry(stored, expected, scope) do
    real = TestDocument.from_stored(stored)

    %{
      op: :delete,
      id: to_string(stored.id),
      stored: stored,
      doc: nil,
      attrs: %{},
      before: render(real, scope),
      after: "",
      expected_updated_at: expected,
      changed: true
    }
  end

  defp create_entry(id, doc, scope, context) do
    label = doc["name"] || "the new test"

    cond do
      doc["type"] not in ["mock", "spy"] ->
        {:error, "#{label}: a change set creates mocks and spies only (type: mock or spy)"}

      (errors = TestText.check(doc, to_string(context.tenant), Map.get(context, :actor))) != [] ->
        {:error, "#{label}: " <> describe(errors)}

      true ->
        {:ok,
         %{
           op: :create,
           id: id || Ash.UUID.generate(),
           stored: nil,
           name: doc["name"],
           doc: doc,
           attrs:
             doc
             |> TestDocument.to_stored()
             |> Map.reject(fn {_key, value} -> is_nil(value) end)
             |> Map.put(:tenant_id, to_string(context.tenant)),
           before: "",
           after: render(doc, scope),
           expected_updated_at: nil,
           changed: true
         }}
    end
  end

  defp update_entry(stored, doc, expected, scope, context) do
    real = TestDocument.from_stored(stored)
    attrs = TestDocument.changed_fields(doc, real)
    label = Explore.label(stored)

    cond do
      attrs == %{} ->
        {:ok, unchanged(stored, real, scope)}

      Map.has_key?(attrs, :type) ->
        {:error,
         "#{label}: a test's type cannot change; delete it and create one of the other type"}

      (errors = TestText.check(doc, to_string(context.tenant), Map.get(context, :actor))) != [] ->
        {:error, "#{label}: " <> describe(errors)}

      true ->
        {:ok,
         %{
           op: :update,
           id: to_string(stored.id),
           stored: stored,
           doc: doc,
           attrs: attrs,
           before: render(real, scope),
           after: render(doc, scope),
           expected_updated_at: expected,
           changed: true
         }}
    end
  end

  defp unchanged(stored, real, scope) do
    text = render(real, scope)

    %{
      op: :update,
      id: to_string(stored.id),
      stored: stored,
      doc: real,
      attrs: %{},
      before: text,
      after: text,
      expected_updated_at: nil,
      changed: false
    }
  end

  defp render(doc, scope), do: doc |> Explore.display_doc(scope) |> TestText.render()

  defp describe(errors) do
    Enum.map_join(errors, "; ", fn
      %{field: nil, message: message} -> message
      %{field: field, message: message} -> "#{field}: #{message}"
    end)
  end

  defp collect(results) do
    case for({:error, message} <- results, do: message) do
      [] ->
        entries = for {:ok, entry} <- results, do: entry
        ids = Enum.map(entries, & &1.id)

        if length(Enum.uniq(ids)) == length(ids),
          do: files_alone(entries),
          else: {:error, "A test appears twice in the changes: give each one change"}

      errors ->
        {:error, Enum.join(errors, "\n") <> "\nNothing was saved."}
    end
  end

  defp files_alone(entries) do
    changed = Enum.filter(entries, & &1.changed)

    filed =
      for %{stored: %{} = stored} <- changed,
          :file in [stored.response_storage_type, stored.request_storage_type],
          do: Explore.label(stored)

    if filed != [] and length(changed) > 1,
      do:
        {:error,
         "#{Enum.join(filed, ", ")}: a test whose body is kept in a file changes only in a set " <>
           "of its own (or with update_test). Nothing was saved."},
      else: {:ok, entries}
  end

  # ── check and save ────────────────────────────────────────────────────

  @doc """
  The check of `entries`: each test's action, changed lines and, for an
  update, the fields it changes. Saves nothing.
  """
  @spec result([map()]) :: map()
  def result(entries) do
    %{
      valid: true,
      tests: Enum.map(entries, &result_row/1),
      changed: Enum.count(entries, & &1.changed)
    }
  end

  defp result_row(entry) do
    %{
      test: entry_label(entry),
      test_id: entry.id,
      action: Atom.to_string(entry.op),
      changed: entry.changed
    }
    |> put_if(entry.stored != nil, :updated_at, entry.stored && entry.stored.updated_at)
    |> put_if(entry.changed, :diff, diff(entry.before, entry.after))
    |> put_if(entry.op == :update and entry.changed, :fields, changed_names(entry.attrs))
  end

  defp entry_label(%{stored: nil} = entry), do: entry[:name] || entry.id
  defp entry_label(entry), do: Explore.label(entry.stored)

  defp changed_names(attrs), do: attrs |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

  defp put_if(map, true, key, value), do: Map.put(map, key, value)
  defp put_if(map, _false, _key, _value), do: map

  @doc """
  `entries` written in one transaction. Options: `:force` (save although a
  draft of one of them is open). `{:ok, result}` with `saved`,
  `tests_saved` and `undo`, or `{:error, message}`; nothing is saved on
  an error.
  """
  @spec save([map()], map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def save(entries, context, opts \\ []) do
    changed = Enum.filter(entries, & &1.changed)

    with :ok <- drafts_allow(changed, context, Keyword.get(opts, :force, false)),
         {:ok, before} <- revisions(changed, context),
         {:ok, written} <- write(changed, context) do
      {:ok, after_rev} = revisions(changed, context)

      {:ok,
       entries
       |> result()
       |> Map.drop([:valid])
       |> Map.merge(%{saved: true, tests_saved: written, undo: undo(changed, before, after_rev)})}
    end
  end

  defp drafts_allow(entries, context, force?) do
    entries
    |> Enum.reject(&(&1.op == :create))
    |> Enum.map(
      &DraftGuard.check(to_string(context.tenant), :test, &1.id, force?, Map.get(context, :actor))
    )
    |> Enum.find(:ok, &match?({:error, _}, &1))
  end

  # Each test's version count: the revision `Testing.TestVersions` numbers
  # its newest version with.
  defp revisions([], _context), do: {:ok, %{}}

  defp revisions(entries, context) do
    ids = Enum.map(entries, & &1.id)

    Test.Version
    |> Ash.Query.filter(version_source_id in ^ids)
    |> Ash.Query.select([:id, :version_source_id])
    |> Ash.read(authorize?: false, tenant: to_string(context.tenant))
    |> case do
      {:ok, versions} ->
        {:ok, Enum.frequencies_by(versions, &to_string(&1.version_source_id))}

      {:error, error} ->
        ErrorLog.log("count the versions of the tests in a change set", error)
        {:error, "The tests' versions could not be read; nothing was saved"}
    end
  end

  defp undo(entries, before, after_rev) do
    %{
      tests:
        Enum.map(entries, fn entry ->
          %{
            test_id: entry.id,
            revision: if(entry.op == :create, do: nil, else: Map.get(before, entry.id)),
            saved_revision: if(entry.op == :delete, do: nil, else: Map.get(after_rev, entry.id))
          }
        end)
    }
  end

  defp write([], _context), do: {:ok, []}

  defp write(entries, context) do
    tenant = to_string(context.tenant)
    actor = Map.get(context, :actor)
    ordered = Enum.sort_by(entries, &%{create: 0, update: 1, delete: 2}[&1.op])

    result =
      Ash.transact([Test], fn ->
        ordered
        |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
          case run(entry, tenant, actor) do
            {:ok, record} ->
              {:cont, {:ok, [{entry, record} | acc]}}

            {:error, error} ->
              Logger.warning(
                "test change set: #{entry_label(entry)} not saved: #{inspect(error)}"
              )

              {:halt, {:error, {entry_label(entry), error}}}
          end
        end)
        |> case do
          {:ok, written} -> written
          # Rolled back with the reason as it is: `Ash.transact/2` wraps an
          # `{:error, term}` returned here in an unknown error.
          {:error, reason} -> Ash.DataLayer.rollback(Test, reason)
        end
      end)

    settle(entries, tenant)

    case result do
      {:ok, written} ->
        {:ok, written |> Enum.reverse() |> Enum.map(&saved_row/1)}

      {:error, {name, error}} ->
        {:error,
         "#{name} could not be saved, so nothing was: " <>
           (DraftGuard.stale_message(error, "test") || inspect(error))}

      {:error, error} ->
        ErrorLog.log("save a test change set", error)
        {:error, "The changes could not be saved: #{inspect(error)}"}
    end
  end

  # The write hooks ran inside the transaction: refresh the matcher once it
  # is over, and set the compiled tests' enabled overlay from what is
  # stored now, so a rolled-back write leaves no trace there.
  defp settle(entries, tenant) do
    TestMatcher.invalidate_for_tenant(tenant)
    ids = Enum.map(entries, & &1.id)

    case Test
         |> Ash.Query.filter(id in ^ids)
         |> Ash.Query.select([:id, :enabled])
         |> Ash.read(authorize?: false, tenant: tenant) do
      {:ok, rows} ->
        enabled = Map.new(rows, &{to_string(&1.id), &1.enabled})
        Enum.each(ids, &TestsRuntime.set_test_enabled(tenant, &1, Map.get(enabled, &1, false)))

      {:error, error} ->
        ErrorLog.log("read the tests a change set wrote", error)
    end
  end

  @write_context %{matcher_refresh: :deferred, warn_on_transaction_hooks?: false}

  defp run(%{op: :create} = entry, tenant, actor) do
    Test
    |> Ash.Changeset.for_create(:create, entry.attrs,
      actor: actor,
      tenant: tenant,
      context: @write_context
    )
    |> Ash.Changeset.force_change_attribute(:id, entry.id)
    |> Ash.create()
  end

  defp run(%{op: :update} = entry, tenant, actor) do
    with {:ok, expected} <- expected(entry) do
      entry.stored
      |> Ash.Changeset.for_update(
        :update,
        Map.put(entry.attrs, :expected_updated_at, expected || entry.stored.updated_at),
        actor: actor,
        tenant: tenant,
        context: @write_context
      )
      |> Ash.update()
    end
  end

  defp run(%{op: :delete} = entry, tenant, actor) do
    with {:ok, expected} <- expected(entry),
         :ok <- still_unchanged(entry, expected || entry.stored.updated_at, tenant) do
      Ash.destroy(entry.stored,
        actor: actor,
        tenant: tenant,
        context: @write_context,
        return_destroyed?: true
      )
    end
  end

  defp expected(%{expected_updated_at: %DateTime{} = at}), do: {:ok, at}

  defp expected(entry) do
    case DraftGuard.parse_expected_updated_at(entry.expected_updated_at, "save_test_changes") do
      {:ok, at} -> {:ok, at}
      {:error, message} -> {:error, message}
    end
  end

  # A delete has no `expected_updated_at` validation of its own: compare it
  # here, against the row as the transaction reads it. Without one given,
  # the test as this call read it is the reference, as for an update, so a
  # test saved since the set was built is never deleted unseen.

  defp still_unchanged(entry, expected, tenant) do
    case Ash.get(Test, entry.id, authorize?: false, tenant: tenant) do
      {:ok, current} ->
        if DateTime.compare(current.updated_at, expected) == :eq,
          do: :ok,
          else: {:error, "stale: it changed at #{current.updated_at} after you read it"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp saved_row({%{op: :delete} = entry, _record}),
    do: %{test: entry_label(entry), test_id: entry.id, deleted: true}

  defp saved_row({entry, record}) do
    %{test: Explore.label(record), test_id: to_string(record.id), updated_at: record.updated_at}
    |> put_if(entry.op == :create, :created, true)
  end

  # ── the answer ────────────────────────────────────────────────────────

  @doc """
  The lines that differ between `before` and `later`, each `"- line"` or
  `"+ line"`, at most #{@diff_cap}, with a count of the rest.
  """
  @spec diff(String.t(), String.t()) :: [String.t()]
  def diff(before, later) do
    lines =
      before
      |> split()
      |> List.myers_difference(split(later))
      |> Enum.flat_map(fn
        {:eq, _lines} -> []
        {:del, lines} -> Enum.map(lines, &("- " <> &1))
        {:ins, lines} -> Enum.map(lines, &("+ " <> &1))
      end)

    if length(lines) > @diff_cap,
      do: Enum.take(lines, @diff_cap) ++ ["… #{length(lines) - @diff_cap} more lines"],
      else: lines
  end

  defp split(""), do: []
  defp split(text), do: String.split(text, "\n")

  # ── reading ───────────────────────────────────────────────────────────

  @doc false
  def read_tests(%{tenant: tenant} = context) when not is_nil(tenant),
    do: Explore.read_tests(to_string(tenant), Map.get(context, :actor))

  def read_tests(_context), do: {:error, "Tenant context required"}

  @doc false
  def scope(context), do: Explore.scope(Map.get(context, :actor), to_string(context.tenant))
end
