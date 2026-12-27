defmodule Alternera.Mcp.TestRefactorTools do
  @moduledoc """
  Tools that change several mocks and spies as one, the tests' counterpart
  of the pipelines' change-set tools:

    * `check_test_changes`: several tests' new texts (or creations and
      deletions) checked together, each one's changed lines and fields,
      saving nothing (`Mcp.TestChangeSet`); also the set an earlier save's
      `undo` or `lint_tests` findings' fixes make.
    * `rename_in_tests`: a host, header, query parameter, `{{VARIABLE}}`
      reference or label renamed in every test, previewed as such a check
      (`Mcp.TestChangePlans`).
    * `replace_in_tests`: a regex replaced in every test's text, previewed
      the same way.
    * `replay_test_changes`: any of these sets replayed on recent recorded
      exchanges, listing the exchanges that would reach another test or a
      different answer (`Mcp.TestReplay`). It reads recorded requests, so
      the assistant has it only where the tenant lets it read traffic.
    * `save_test_changes`: saves `changes`, or the `rename`, `replace`,
      `lint_fixes` or `undo` previewed, in one transaction, all or none,
      and returns its `undo`.

  The previews save nothing; only `save_test_changes` writes, and the
  assistant asks before it runs (`Assistant.ToolScope`, the `writes`
  group). A rename, replace, lint fix or undo is rebuilt from the stored
  tests when it is saved, so what is saved is what a preview of the same
  arguments shows, and a test changed in between is refused by its
  `updated_at`.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Mcp.TestChangePlans
  alias Alternera.Mcp.TestChangeSet
  alias Alternera.Mcp.TestReplay

  json_api do
    type "test-change-operation"

    routes do
      base "/tenants/:tenant_id"
      route :post, "/tests/changes", :save_test_changes
      route :post, "/tests/changes/check", :check_test_changes
      route :post, "/tests/changes/rename", :rename_in_tests
      route :post, "/tests/changes/replace", :replace_in_tests
      route :post, "/tests/changes/replay", :replay_test_changes
    end
  end

  actions do
    action :check_test_changes, :map do
      description """
      Check several mocks' and spies' changes together, saving nothing.
      """

      argument :changes, {:array, :map} do
        description "[{test: id or name, text: its whole new text, as get_test with " <>
                      "as_text gives it}]; {text, create: true} adds one; " <>
                      "{test, delete: true} deletes one"
      end

      argument :undo, :map do
        description "An earlier save_test_changes' undo: check undoing it"
      end

      argument :lint_fixes, {:array, :map} do
        description "lint_tests findings' fix values: check applying them"
      end

      run fn input, context -> check(input.arguments, context) end
    end

    action :rename_in_tests, :map do
      description """
      Preview renaming a name in every mock and spy, saving nothing.
      """

      argument :kind, :string do
        description "host, header, query, variable ({{NAME}} references) or label"
        allow_nil? false
      end

      argument :name, :string do
        description "The name now"
        allow_nil? false
      end

      argument :new_name, :string do
        description "The new name"
        allow_nil? false
      end

      run fn input, context -> rename(input.arguments, context) end
    end

    action :replace_in_tests, :map do
      description """
      Preview a regex replaced in every mock's and spy's text, saving nothing.
      """

      argument :pattern, :string do
        description "A regex, matched per line, as grep_tests takes it"
        allow_nil? false
      end

      argument :replacement, :string do
        description ~s|What replaces each match; \\1 is a group; "" removes it|
        allow_nil? false
      end

      argument :literal, :boolean do
        description "true: pattern and replacement are plain text"
        default false
      end

      argument :case_sensitive, :boolean do
        description "true: match case"
        default false
      end

      argument :test, :string do
        description "Only this test (id or name)"
      end

      argument :type, :string do
        description "Only mock or spy"
      end

      argument :enabled, :boolean do
        description "Only enabled (true) or disabled (false) tests"
      end

      run fn input, context -> replace(input.arguments, context) end
    end

    action :replay_test_changes, :map do
      description """
      Replay a change of mocks and spies on recent recorded requests:
      which would reach another test or a different answer. Saves nothing.
      """

      argument :changes, {:array, :map} do
        description "As check_test_changes"
      end

      argument :rename, :map do
        description "rename_in_tests' arguments"
      end

      argument :replace, :map do
        description "replace_in_tests' arguments"
      end

      argument :undo, :map do
        description "An earlier save's undo"
      end

      argument :lint_fixes, {:array, :map} do
        description "lint_tests findings' fix values"
      end

      argument :exchanges, :integer do
        description "The newest N recorded exchanges (default 50)"
        constraints min: 1, max: 200
      end

      argument :hours, :integer do
        description "How far back to read them (default 24)"
        constraints min: 1, max: 168
      end

      argument :host, :string do
        description "Only exchanges whose URL's host (and port) contains this"
      end

      run fn input, context -> replay(input.arguments, context) end
    end

    action :save_test_changes, :map do
      description """
      Save several mocks and spies in one transaction, all or none: changes,
      or a previewed rename or replace (the same arguments), lint findings'
      fixes, or an earlier save's undo.
      """

      argument :changes, {:array, :map} do
        description "[{test, text, expected_updated_at?}], as check_test_changes"
      end

      argument :rename, :map do
        description "rename_in_tests' arguments"
      end

      argument :replace, :map do
        description "replace_in_tests' arguments"
      end

      argument :undo, :map do
        description "An earlier save's undo, as it returned it: restores what it changed"
      end

      argument :lint_fixes, {:array, :map} do
        description "lint_tests findings' fix values to apply"
      end

      argument :force, :boolean do
        description "true: save although a test has unsaved edits open"
        default false
      end

      run fn input, context -> save(input.arguments, context) end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :check_test_changes,
             :rename_in_tests,
             :replace_in_tests,
             :replay_test_changes
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action(:save_test_changes) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  @set_keys [:changes, :rename, :replace, :undo, :lint_fixes]

  @doc false
  def check(arguments, context) do
    case given(arguments, [:changes, :undo, :lint_fixes]) do
      [key] -> preview(arguments, key, context)
      _none_or_more -> {:error, "Give one of changes, undo or lint_fixes"}
    end
  end

  @doc false
  def rename(arguments, context) do
    with {:ok, plan} <- TestChangePlans.rename(arguments, context),
         {:ok, entries} <- TestChangeSet.entries_for_docs(plan.docs, context) do
      {:ok,
       entries
       |> TestChangeSet.result()
       |> Map.merge(%{places: plan.places, saved: false})
       |> put_unless_empty(:notes, plan.notes)
       |> Map.put(:next, "save_test_changes with rename: these arguments saves it")}
    end
  end

  @doc false
  def replace(arguments, context) do
    with {:ok, plan} <- TestChangePlans.replace(arguments, context),
         {:ok, entries} <- TestChangeSet.read(plan.texts, context) do
      lines = Map.new(plan.tests, &{&1.test_id, &1.lines_changed})

      {:ok,
       entries
       |> TestChangeSet.result()
       |> Map.update!(:tests, fn rows ->
         Enum.map(rows, &Map.put(&1, :lines_changed, Map.get(lines, &1.test_id)))
       end)
       |> Map.put(:saved, false)
       |> Map.put(:next, "save_test_changes with replace: these arguments saves it")}
    end
  end

  @doc false
  def replay(arguments, context) do
    case given(arguments, @set_keys) do
      [key] ->
        with {:ok, entries, _notes} <- entries(key, arguments[key], context) do
          TestReplay.compare(entries, context,
            count: arguments[:exchanges] || 50,
            hours: arguments[:hours] || 24,
            host: arguments[:host]
          )
        end

      _none_or_more ->
        {:error, "Give exactly one of changes, rename, replace, undo or lint_fixes"}
    end
  end

  @doc false
  def save(arguments, context) do
    case given(arguments, @set_keys) do
      [key] ->
        with {:ok, entries, notes} <- entries(key, arguments[key], context),
             {:ok, saved} <-
               TestChangeSet.save(entries, context, force: arguments[:force] == true) do
          {:ok, put_unless_empty(saved, :notes, notes)}
        end

      _none_or_more ->
        {:error, "Give exactly one of changes, rename, replace, undo or lint_fixes"}
    end
  end

  defp preview(arguments, key, context) do
    with {:ok, entries, notes} <- entries(key, arguments[key], context) do
      {:ok,
       entries
       |> TestChangeSet.result()
       |> Map.put(:saved, false)
       |> put_unless_empty(:notes, notes)
       |> Map.put(:next, "save_test_changes with #{key}: these arguments saves it")}
    end
  end

  # The set each argument builds, rebuilt from the stored tests on each call.
  defp entries(:changes, changes, context) do
    with {:ok, entries} <- TestChangeSet.read(changes, context), do: {:ok, entries, []}
  end

  defp entries(:rename, arguments, context) do
    with {:ok, plan} <- TestChangePlans.rename(atomize(arguments, rename_keys()), context),
         {:ok, entries} <- TestChangeSet.entries_for_docs(plan.docs, context),
         do: {:ok, entries, plan.notes}
  end

  defp entries(:replace, arguments, context) do
    with {:ok, plan} <- TestChangePlans.replace(atomize(arguments, replace_keys()), context),
         {:ok, entries} <- TestChangeSet.read(plan.texts, context),
         do: {:ok, entries, []}
  end

  defp entries(:undo, undo, context) do
    with {:ok, plan} <- TestChangePlans.undo(undo, context),
         {:ok, entries} <- TestChangeSet.entries_for_docs(plan.docs, context),
         do: {:ok, entries, plan.notes}
  end

  defp entries(:lint_fixes, fixes, context) do
    with {:ok, plan} <- TestChangePlans.lint_fixes(fixes, context),
         {:ok, entries} <- TestChangeSet.entries_for_docs(plan.docs, context),
         do: {:ok, entries, plan.notes}
  end

  defp given(arguments, keys), do: for(key <- keys, arguments[key] not in [nil, []], do: key)

  defp rename_keys, do: [:kind, :name, :new_name]

  defp replace_keys,
    do: [:pattern, :replacement, :literal, :case_sensitive, :test, :type, :enabled]

  # The nested arguments arrive as JSON objects: string keys, the known ones
  # taken.
  defp atomize(map, keys) when is_map(map) do
    for key <- keys,
        value = Map.get(map, key, Map.get(map, Atom.to_string(key))),
        not is_nil(value),
        into: %{},
        do: {key, value}
  end

  defp atomize(_other, _keys), do: %{}

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)
end
