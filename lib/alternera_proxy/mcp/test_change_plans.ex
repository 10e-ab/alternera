defmodule AlterneraProxy.Mcp.TestChangePlans do
  @moduledoc """
  The change sets (`Mcp.TestChangeSet`) that the tests' refactor tools
  build from their arguments, so that a preview and the save of the same
  arguments rebuild the same set from the stored tests:

    * `rename/2` (`rename_in_tests`): a host, header, query parameter,
      `{{VARIABLE}}` reference or label key renamed in every test that
      names it;
    * `replace/2` (`replace_in_tests`): a regex replaced per line of every
      test's text, as `grep_tests` matches it;
    * `lint_fixes/2`: `lint_tests` findings' fixes, matched against a lint
      run now, so a fix that no longer applies is refused;
    * `undo/2`: what an earlier `save_test_changes` changed, restored from
      the tests' versions (`Testing.TestVersions`).

  Each returns `{:ok, %{docs, notes}}` (`docs` as
  `TestChangeSet.entries_for_docs/2` takes them, or `texts`, changes as
  `TestChangeSet.read/2` takes them) or `{:error, message}`.
  """

  require Logger

  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Mcp.TestChangeSet
  alias AlterneraProxy.Mcp.TestExploreTools
  alias AlterneraProxy.RegexCache
  alias AlterneraProxy.Testing.Explore
  alias AlterneraProxy.Testing.Explore.Lint
  alias AlterneraProxy.Testing.TestDocument
  alias AlterneraProxy.Testing.TestMasking
  alias AlterneraProxy.Testing.TestText
  alias AlterneraProxy.Testing.TestVersions

  @rename_kinds ~w(host header query variable label)
  @name_keys ~w(pattern name key field header_name param_name)

  @doc "The kinds `rename/2` takes."
  @spec rename_kinds() :: [String.t()]
  def rename_kinds, do: @rename_kinds

  # ── rename ────────────────────────────────────────────────────────────

  @doc """
  `name` of `kind` renamed to `new_name` in every test that names it
  (`Testing.Explore.references/4` finds the same places).

    * `host`: a `host_pattern` that is the host (`*.host` keeps its `*.`
      and a `:port` its port), and the host in `host` and `url` condition
      rows' patterns;
    * `header` / `query`: condition rows and assertions that name it, a
      mock's response headers, and the request a test was made from;
    * `variable`: every `{{NAME}}` reference. The variable itself is not
      renamed here (`update_variable`);
    * `label`: a label's key.

  Header, query and label names are compared ignoring case; a host too.
  """
  @spec rename(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def rename(arguments, context) do
    kind = arguments[:kind]
    old = trim(arguments[:name])
    new = trim(arguments[:new_name])

    with :ok <- rename_arguments(kind, old, new),
         {:ok, tests} <- TestChangeSet.read_tests(context),
         {:ok, rewrite} <- rewriter(kind, old, new) do
      docs =
        for test <- tests,
            real = TestDocument.from_stored(test),
            doc = rewrite.(real),
            TestDocument.changed_fields(doc, real) != %{},
            do: {:update, test, doc}

      case docs do
        [] ->
          {:error, "No test names the #{kind} #{inspect(old)}: nothing to rename"}

        docs ->
          {:ok,
           %{
             docs: docs,
             places:
               Enum.map(docs, fn {:update, test, doc} ->
                 %{
                   test: Explore.label(test),
                   test_id: to_string(test.id),
                   fields:
                     doc
                     |> TestDocument.changed_fields(TestDocument.from_stored(test))
                     |> Map.keys()
                     |> Enum.map(&to_string/1)
                     |> Enum.sort()
                 }
               end),
             notes: rename_notes(kind, new)
           }}
      end
    end
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(_value), do: nil

  defp rename_arguments(kind, _old, _new) when kind not in @rename_kinds,
    do: {:error, "kind must be one of #{Enum.join(@rename_kinds, ", ")}, not #{inspect(kind)}"}

  defp rename_arguments(_kind, old, new) when old in [nil, ""] or new in [nil, ""],
    do: {:error, "Give name and new_name"}

  defp rename_arguments("variable", _old, new) do
    if new =~ ~r/^[A-Z0-9_]+$/,
      do: :ok,
      else: {:error, "A variable name is uppercase letters, digits and underscores"}
  end

  defp rename_arguments(_kind, old, new) do
    if String.downcase(old) == String.downcase(new),
      do: {:error, "new_name is the same name"},
      else: :ok
  end

  defp rename_notes("variable", new),
    do: [
      "Only the {{…}} references are renamed. Rename the variable itself to #{new} with " <>
        "update_variable, or the tests compare {{#{new}}} as written."
    ]

  defp rename_notes(_kind, _new), do: []

  defp rewriter("label", old, new) do
    {:ok,
     fn doc ->
       Map.update(doc, "labels", %{}, fn labels ->
         Map.new(labels || %{}, fn {key, value} ->
           if same?(key, old), do: {new, value}, else: {key, value}
         end)
       end)
     end}
  end

  defp rewriter("variable", old, new) do
    {:ok, fn doc -> deep_replace(doc, "{{#{old}}}", "{{#{new}}}") end}
  end

  defp rewriter("header", old, new) do
    {:ok,
     fn doc ->
       doc
       |> Map.update(
         "conditions",
         [],
         &Enum.map(&1 || [], fn row -> rename_entry(row, :header, old, new) end)
       )
       |> Map.update("assertions", %{}, &rename_entries(&1, :header, old, new))
       |> Map.update("response_headers", [], fn rows ->
         Enum.map(rows || [], fn row ->
           if same?(row["name"], old), do: Map.put(row, "name", new), else: row
         end)
       end)
       |> Map.update("request_headers", %{}, &rename_key(&1, old, new))
     end}
  end

  defp rewriter("query", old, new) do
    {:ok,
     fn doc ->
       doc
       |> Map.update(
         "conditions",
         [],
         &Enum.map(&1 || [], fn row -> rename_entry(row, :query, old, new) end)
       )
       |> Map.update("assertions", %{}, &rename_entries(&1, :query, old, new))
       |> Map.update("query_params", %{}, &rename_key(&1, old, new))
     end}
  end

  defp rewriter("host", old, new) do
    case RegexCache.compile("(?<![A-Za-z0-9.-])" <> Regex.escape(old) <> "(?![A-Za-z0-9-])", "i") do
      {:ok, regex} ->
        {:ok,
         fn doc ->
           doc
           |> Map.update("host_pattern", nil, &rename_host_pattern(&1, old, new))
           |> Map.update("conditions", [], fn rows ->
             Enum.map(rows || [], &rename_host_row(&1, regex, new))
           end)
         end}

      {:error, reason} ->
        Logger.error(
          "rename_in_tests: the host #{inspect(old)} does not compile: #{inspect(reason)}"
        )

        {:error, "The host #{inspect(old)} cannot be searched for"}
    end
  end

  defp rename_host_pattern(nil, _old, _new), do: nil

  defp rename_host_pattern(pattern, old, new) do
    {host, port} =
      case String.split(pattern, ":", parts: 2) do
        [host, port] -> {host, ":" <> port}
        [host] -> {host, ""}
      end

    cond do
      same?(host, old) -> new <> port
      same?(host, "*." <> old) -> "*." <> new <> port
      true -> pattern
    end
  end

  defp rename_host_row(%{"type" => type} = row, regex, new) when type in ["host", "url"] do
    Enum.reduce(["pattern", "value"], row, fn key, row ->
      case Map.get(row, key) do
        value when is_binary(value) ->
          case RegexCache.replace(regex, value, fn _match -> new end) do
            {:ok, replaced} ->
              Map.put(row, key, replaced)

            {:error, reason} ->
              Logger.warning(
                "rename_in_tests: a host row ran past the match limit: #{inspect(reason)}"
              )

              row
          end

        _other ->
          row
      end
    end)
  end

  defp rename_host_row(row, _regex, _new), do: row

  # An entry (a condition row or an assertion) of `kind` naming `old`: the
  # key that holds the name gets `new`.
  defp rename_entry(%{"type" => type} = entry, kind, old, new) do
    if TestMasking.keyed_kind(type) == kind do
      case Enum.find(@name_keys, &(is_binary(entry[&1]) and entry[&1] != "")) do
        nil -> entry
        key -> if same?(entry[key], old), do: Map.put(entry, key, new), else: entry
      end
    else
      entry
    end
  end

  defp rename_entry(entry, _kind, _old, _new), do: entry

  defp rename_entries(%{"type" => _type} = entry, kind, old, new) do
    entry
    |> rename_entry(kind, old, new)
    |> Map.new(fn {key, value} -> {key, rename_entries(value, kind, old, new)} end)
  end

  defp rename_entries(map, kind, old, new) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, rename_entries(value, kind, old, new)} end)

  defp rename_entries(list, kind, old, new) when is_list(list),
    do: Enum.map(list, &rename_entries(&1, kind, old, new))

  defp rename_entries(other, _kind, _old, _new), do: other

  defp rename_key(map, old, new) when is_map(map) do
    Map.new(map, fn {key, value} -> if same?(key, old), do: {new, value}, else: {key, value} end)
  end

  defp rename_key(other, _old, _new), do: other

  defp deep_replace(value, old, new) when is_binary(value), do: String.replace(value, old, new)

  defp deep_replace(map, old, new) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, deep_replace(value, old, new)} end)

  defp deep_replace(list, old, new) when is_list(list),
    do: Enum.map(list, &deep_replace(&1, old, new))

  defp deep_replace(other, _old, _new), do: other

  defp same?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same?(a, b) when is_atom(a) and not is_nil(a), do: same?(Atom.to_string(a), b)
  defp same?(_a, _b), do: false

  # ── replace ───────────────────────────────────────────────────────────

  @doc """
  `pattern` replaced with `replacement` in each line of every test's text
  (as `get_test` with `as_text: true` shows it), in the tests the filters
  keep (`test`, `type`, `enabled`). A replacement string refers to groups
  as `\\\\1`; with `literal: true` it is put in as written.
  """
  @spec replace(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def replace(arguments, context) do
    literal? = arguments[:literal] == true

    with {:ok, regex} <-
           Explore.compile(arguments[:pattern] || "",
             literal: literal?,
             case_sensitive: arguments[:case_sensitive]
           ),
         {:ok, replacement} <- replacement(arguments[:replacement], literal?),
         {:ok, tests} <- TestChangeSet.read_tests(context),
         {:ok, kept} <- keep(tests, arguments) do
      scope = TestChangeSet.scope(context)

      kept
      |> Enum.map(&replace_in(&1, regex, replacement, scope))
      |> collect(arguments[:pattern])
    end
  end

  defp replacement(nil, _literal?), do: {:error, "Give replacement (\"\" removes the matches)"}
  defp replacement("", _literal?), do: {:ok, ""}
  defp replacement(text, true) when is_binary(text), do: {:ok, fn _match -> text end}
  defp replacement(text, false) when is_binary(text), do: {:ok, text}

  defp keep(tests, arguments) do
    tests =
      tests
      |> keep_if(arguments[:type], &(to_string(&1.type) == arguments[:type]))
      |> keep_if(arguments[:enabled], &(&1.enabled == arguments[:enabled]))

    case arguments[:test] do
      blank when blank in [nil, ""] -> {:ok, tests}
      ref -> with {:ok, test} <- Explore.find_test(tests, ref), do: {:ok, [test]}
    end
  end

  defp keep_if(tests, nil, _keep?), do: tests
  defp keep_if(tests, _value, keep?), do: Enum.filter(tests, keep?)

  defp replace_in(test, regex, replacement, scope) do
    text = Explore.text(test, scope)

    text
    |> String.split("\n")
    |> Enum.reduce_while({:ok, [], 0}, fn line, {:ok, acc, count} ->
      case RegexCache.replace(regex, line, replacement) do
        {:ok, ^line} -> {:cont, {:ok, [line | acc], count}}
        {:ok, changed} -> {:cont, {:ok, [changed | acc], count + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, _lines, 0} ->
        :unchanged

      {:ok, lines, count} ->
        {:changed,
         %{
           test: to_string(test.id),
           text: lines |> Enum.reverse() |> Enum.join("\n"),
           expected_updated_at: test.updated_at
         }, %{test: Explore.label(test), test_id: to_string(test.id), lines_changed: count}}

      {:error, reason} ->
        Logger.warning(
          "replace_in_tests: #{test.id} ran past the match limit: #{inspect(reason)}"
        )

        {:error, "#{Explore.label(test)}: the pattern ran past the match limit"}
    end
  end

  defp collect(results, pattern) do
    case for({:error, message} <- results, do: message) do
      [] ->
        case for({:changed, change, summary} <- results, do: {change, summary}) do
          [] ->
            {:error, "No test's text matches #{inspect(pattern)}: nothing to replace"}

          changed ->
            {:ok,
             %{texts: Enum.map(changed, &elem(&1, 0)), tests: Enum.map(changed, &elem(&1, 1))}}
        end

      errors ->
        {:error, Enum.join(errors, "\n")}
    end
  end

  # ── lint fixes ────────────────────────────────────────────────────────

  @doc """
  `lint_tests` findings' `fix` values, matched against a lint run now: a
  fix that no longer applies is refused, naming it, and nothing is fixed.
  """
  @spec lint_fixes([map()], map()) :: {:ok, map()} | {:error, String.t()}
  def lint_fixes(fixes, context) when is_list(fixes) and fixes != [] do
    fixes = Enum.map(fixes, &normalize_fix/1)

    with :ok <- fixable(fixes),
         {:ok, current} <- current_fixes(fixes, context),
         :ok <- still_apply(fixes, current),
         {:ok, tests} <- TestChangeSet.read_tests(context) do
      by_id = Map.new(tests, &{to_string(&1.id), &1})

      docs =
        fixes
        |> Enum.group_by(& &1.test_id)
        |> Enum.map(fn {id, fixes} ->
          test = Map.fetch!(by_id, id)

          doc =
            Enum.reduce(fixes, TestDocument.from_stored(test), fn fix, doc ->
              Enum.reduce(fix.set, doc, fn {field, value}, doc -> Map.put(doc, field, value) end)
            end)

          {:update, test, doc}
        end)

      {:ok, %{docs: docs, notes: []}}
    end
  end

  def lint_fixes(_fixes, _context),
    do: {:error, "Give lint_fixes: the fix of each lint_tests finding to apply"}

  defp normalize_fix(fix) when is_map(fix) do
    set = field(fix, :set) || %{}

    %{
      check: field(fix, :check),
      test_id: to_string(field(fix, :test_id)),
      set: Map.new(set, fn {key, value} -> {to_string(key), value} end)
    }
  end

  defp normalize_fix(_fix), do: %{check: nil, test_id: nil, set: %{}}

  defp fixable(fixes) do
    case Enum.reject(fixes, &(&1.check in Lint.fixable())) do
      [] -> :ok
      other -> {:error, "Not a fix lint_tests gives: #{inspect(other)}"}
    end
  end

  defp current_fixes(fixes, context) do
    checks = fixes |> Enum.map(& &1.check) |> Enum.uniq()

    case TestExploreTools.lint(%{checks: checks}, context) do
      {:ok, %{findings: findings}} -> {:ok, for(%{fix: fix} <- findings, do: normalize_fix(fix))}
      {:error, message} -> {:error, "lint_tests could not run: #{message}"}
    end
  end

  defp still_apply(fixes, current) do
    case Enum.reject(fixes, &(&1 in current)) do
      [] ->
        :ok

      gone ->
        {:error,
         "These fixes no longer apply (run lint_tests again): " <>
           Enum.map_join(gone, "; ", &"#{&1.check} #{&1.test_id}") <> ". Nothing was fixed."}
    end
  end

  # ── undo ──────────────────────────────────────────────────────────────

  @doc """
  The set restoring what an earlier save changed, as its `undo` names it:

    * a test it changed gets the version it had before back;
    * one it created is deleted;
    * one it deleted is created again with its id and its fields as its
      last version held them (a body that was kept in a file is not kept
      in a version: such a test is refused).

  A test saved again since (its newest version is not the one the save
  left) is refused, saying which, so an undo never overwrites later work.
  """
  @spec undo(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def undo(undo, context) when is_map(undo) do
    with {:ok, entries} <- undo_entries(undo),
         {:ok, tests} <- TestChangeSet.read_tests(context) do
      by_id = Map.new(tests, &{to_string(&1.id), &1})
      tenant = to_string(context.tenant)

      entries
      |> Enum.map(&undo_one(&1, Map.get(by_id, &1.id), tenant))
      |> then(fn results ->
        case for({:error, message} <- results, do: message) do
          [] -> {:ok, %{docs: for({:ok, doc} <- results, do: doc), notes: []}}
          errors -> {:error, Enum.join(errors, "\n") <> "\nNothing was undone."}
        end
      end)
    end
  end

  def undo(_undo, _context), do: {:error, "Give undo as an earlier save_test_changes returned it"}

  defp undo_entries(undo) do
    case field(undo, :tests) do
      [_ | _] = list ->
        {:ok,
         Enum.map(list, fn entry ->
           %{
             id: to_string(field(entry, :test_id)),
             revision: revision(field(entry, :revision)),
             saved_revision: revision(field(entry, :saved_revision))
           }
         end)}

      _none ->
        {:error, "undo names no tests: give it as save_test_changes returned it"}
    end
  end

  defp revision(value) when is_integer(value), do: value

  defp revision(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _other -> nil
    end
  end

  defp revision(_value), do: nil

  # Created by the save: deleted again.
  defp undo_one(%{revision: nil} = entry, current, tenant) do
    case current do
      nil ->
        {:error, "#{entry.id}: the test the save created is gone already"}

      current ->
        with :ok <- unchanged(entry, current, tenant), do: {:ok, {:delete, current}}
    end
  end

  # Deleted by the save: created again with its id.
  defp undo_one(%{saved_revision: nil} = entry, nil, tenant) do
    with {:ok, state} <- state_at(entry, tenant),
         :ok <- no_file(entry, state) do
      {:ok, {:create, entry.id, TestVersions.document(state)}}
    end
  end

  defp undo_one(%{saved_revision: nil} = entry, _current, _tenant),
    do: {:error, "#{entry.id}: the test the save deleted exists again"}

  defp undo_one(entry, nil, _tenant), do: {:error, "#{entry.id}: the test was deleted since"}

  defp undo_one(entry, current, tenant) do
    with :ok <- unchanged(entry, current, tenant),
         {:ok, state} <- state_at(entry, tenant) do
      real = TestDocument.from_stored(current)
      old = TestVersions.document(state)

      # The fields the text and the save carry, from the old version; the
      # system's own (bookkeeping, a body kept in a file) stay as they are.
      doc = Enum.reduce(TestText.text_fields(), real, &Map.put(&2, &1, old[&1]))
      {:ok, {:update, current, doc}}
    end
  end

  defp unchanged(entry, current, tenant) do
    case versions(entry.id, tenant) do
      {:ok, versions} ->
        newest = versions |> List.first() |> then(&(&1 && &1.revision))

        if newest == entry.saved_revision,
          do: :ok,
          else:
            {:error,
             "#{Explore.label(current)} was saved again since (version #{newest}, the save " <>
               "left #{entry.saved_revision}); undo would overwrite that"}

      {:error, message} ->
        {:error, message}
    end
  end

  defp state_at(entry, tenant) do
    with {:ok, versions} <- versions(entry.id, tenant) do
      case Enum.find(versions, &(&1.revision == entry.revision)) do
        nil -> {:error, "#{entry.id}: version #{entry.revision} is not kept"}
        version -> {:ok, version.state}
      end
    end
  end

  defp versions(id, tenant) do
    case TestVersions.read(id, tenant) do
      {:ok, versions} ->
        {:ok, versions}

      {:error, error} ->
        ErrorLog.log("read the versions of test #{id} to undo a change", error)
        {:error, "#{id}: its versions could not be read"}
    end
  end

  defp no_file(entry, state) do
    if state["response_storage_type"] in ["file", :file] or
         state["request_storage_type"] in ["file", :file],
       do:
         {:error,
          "#{entry.id}: its body was kept in a file, which went with it; it cannot come back"},
       else: :ok
  end

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp field(_other, _key), do: nil
end
