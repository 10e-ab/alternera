defmodule Alternera.Mcp.PipelineRefactorTools do
  @moduledoc """
  Tools that change several pipelines as one, the way a coding agent edits
  several files of a repository and runs the tests over all of them
  (research: `docs/PIPELINE_QUERY_RESEARCH.md`).

    * `check_pipeline_changes`: several pipelines' new texts checked
      together, each one's changed lines and what it would remove, and the
      tests of every changed pipeline and of their callers run with all
      the changes in place (`Mcp.PipelineChangeSet`); with `replay`,
      each changed pipeline also run old and new on the exchanges it last
      ran on (`Mcp.PipelineReplay`); with `lint_fixes`, the change set
      that applies `lint_pipelines` findings' fixes (`Mcp.PipelineLintFix`).
    * `create_pipeline_tests_from_traffic`: a test saved from a recorded
      exchange for each pipeline without tests
      (`Mcp.PipelineTestsFromTraffic`).
    * `rename_in_pipelines`: a store, variable, step, parameter or context
      name renamed everywhere it is used (`Mcp.PipelineRename`), previewed
      as such a check.
    * `replace_in_pipelines`: a regex replaced in every pipeline's text
      (`Mcp.PipelineReplace`), previewed the same way.
    * `extract_pipeline` and `inline_pipeline`: steps moved into a new
      private pipeline that a Call step runs, or a Call step replaced by
      the called pipeline's steps (`Mcp.PipelineExtract`), previewed the
      same way.
    * `save_pipeline_changes`: saves `changes`, or the `rename`,
      `replace`, `extract` or `inline` previewed, in one transaction, and
      returns its `undo`; given back as `undo`, that restores what the save
      changed (`Mcp.PipelineUndo`), previewed by `check_pipeline_changes`.

  The three previews save nothing and read what `get_pipeline_text` reads;
  only `save_pipeline_changes` writes, and the assistant asks before it
  runs (`Assistant.ToolScope`, the `writes` group). A rename or replace is
  rebuilt from the stored pipelines when it is saved, so what is saved is
  what a preview of the same arguments shows, and a pipeline changed in
  between is refused by its `updated_at`.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Assistant.RequestWork
  alias Alternera.Mcp.PipelineChangeSet
  alias Alternera.Mcp.PipelineExtract
  alias Alternera.Mcp.PipelineLintFix
  alias Alternera.Mcp.PipelineRename
  alias Alternera.Mcp.PipelineReplace
  alias Alternera.Mcp.PipelineReplay
  alias Alternera.Mcp.PipelineTestsFromTraffic
  alias Alternera.Mcp.PipelineUndo

  json_api do
    type "pipeline-change-operation"

    routes do
      base "/tenants/:tenant_id"
      route :post, "/pipelines/changes", :save_pipeline_changes
      route :post, "/pipelines/changes/check", :check_pipeline_changes
      route :post, "/pipelines/changes/rename", :rename_in_pipelines
      route :post, "/pipelines/changes/replace", :replace_in_pipelines
      route :post, "/pipelines/changes/extract", :extract_pipeline
      route :post, "/pipelines/changes/inline", :inline_pipeline
      route :post, "/pipelines/tests-from-traffic", :create_pipeline_tests_from_traffic
    end
  end

  actions do
    action :check_pipeline_changes, :map do
      description """
      Check several pipelines' new texts together, saving nothing.
      """

      argument :changes, {:array, :map} do
        description "[{pipeline: name or id, text: its whole new YAML text}]; " <>
                      "{pipeline: new name, text, create: true} adds one; " <>
                      "{pipeline, delete: true} deletes one, with its tests"
      end

      argument :undo, :map do
        description "An earlier save_pipeline_changes' undo: check undoing it"
      end

      argument :lint_fixes, {:array, :map} do
        description "lint_pipelines findings' fix values: check applying them"
      end

      argument :replay, :integer do
        description "Also run each changed pipeline, old and new, on the last N " <>
                      "(1-#{PipelineReplay.max()}) recorded exchanges it ran on and " <>
                      "list those answered differently"

        constraints min: 1, max: 20
      end

      run fn input, context -> check(input.arguments, context) end
    end

    action :rename_in_pipelines, :map do
      description """
      Preview renaming a name everywhere it is used, saving nothing.
      """

      argument :kind, :string do
        description "store, var, step, step_output, input, inner, context or pipeline " <>
                      "(a pipeline's own name, and the calls that name it)"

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

      argument :pipeline, :string do
        description "The pipeline that has or declares it (all kinds but store and pipeline)"
      end

      argument :step, :string do
        description "step_output: the id of the step whose output key it is"
      end

      argument :output, :string do
        description "step_output: the output the key is in (default outputs)"
      end

      run fn input, context -> rename(input.arguments, context) end
    end

    action :replace_in_pipelines, :map do
      description """
      Preview a regex replaced in every pipeline's text, saving nothing.
      """

      argument :pattern, :string do
        description "A regex, matched per line, as grep_pipelines takes it"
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

      argument :pipeline, :string do
        description "Only this pipeline (name or id)"
      end

      argument :private, :boolean do
        description "Only private (true) or public (false) pipelines"
      end

      argument :enabled, :boolean do
        description "Only enabled (true) or disabled (false) pipelines"
      end

      run fn input, context -> replace(input.arguments, context) end
    end

    action :extract_pipeline, :map do
      description """
      Preview moving steps into a new private pipeline that a Call step in
      their place runs, saving nothing.
      """

      argument :pipeline, :string do
        description "The pipeline the steps are in (name or id)"
        allow_nil? false
      end

      argument :steps, {:array, :string} do
        description "The ids of the steps to move: side by side, in a row"
        allow_nil? false
      end

      argument :name, :string do
        description "The new pipeline's name"
        allow_nil? false
      end

      argument :call_step, :string do
        description "The Call step's id (default call-<name>)"
      end

      run fn input, context -> extract(input.arguments, context) end
    end

    action :inline_pipeline, :map do
      description """
      Preview replacing a Call step with the called pipeline's steps,
      saving nothing.
      """

      argument :pipeline, :string do
        description "The pipeline with the Call step (name or id)"
        allow_nil? false
      end

      argument :step, :string do
        description "The Call step's id"
        allow_nil? false
      end

      argument :delete_callee, :boolean do
        description "true: delete the called pipeline too, with its tests"
        default false
      end

      run fn input, context -> inline(input.arguments, context) end
    end

    action :create_pipeline_tests_from_traffic, :map do
      description """
      Save pipeline tests from recorded exchanges for pipelines without tests.
      """

      argument :pipelines, {:array, :string} do
        description "The pipelines (names or ids); default every enabled public one without tests"
      end

      argument :per_pipeline, :integer do
        description "Tests per pipeline (default 1)"
        constraints min: 1, max: 5
      end

      argument :pipeline_itself, :boolean, description: RequestWork.itself_argument()

      run fn input, context ->
        with :ok <-
               RequestWork.check(:create_pipeline_tests_from_traffic, input.arguments, context),
             do: PipelineTestsFromTraffic.create(input.arguments, context)
      end
    end

    action :save_pipeline_changes, :map do
      description """
      Save several pipelines in one transaction: changes, or a previewed
      rename, replace, extract or inline (the same arguments), lint
      findings' fixes, or an earlier save's undo.
      """

      argument :changes, {:array, :map} do
        description "[{pipeline, text, expected_updated_at?}], as check_pipeline_changes"
      end

      argument :rename, :map do
        description "rename_in_pipelines' arguments"
      end

      argument :replace, :map do
        description "replace_in_pipelines' arguments"
      end

      argument :extract, :map do
        description "extract_pipeline's arguments"
      end

      argument :inline, :map do
        description "inline_pipeline's arguments"
      end

      argument :undo, :map do
        description "An earlier save's undo, as it returned it: restores what it changed"
      end

      argument :lint_fixes, {:array, :map} do
        description "lint_pipelines findings' fix values to apply"
      end

      argument :allow_failing_tests, :boolean do
        description "true: save although tests fail"
        default false
      end

      argument :force, :boolean do
        description "true: save although a pipeline has unsaved edits open"
        default false
      end

      argument :pipeline_itself, :boolean, description: RequestWork.itself_argument()

      run fn input, context ->
        with :ok <- RequestWork.check(:save_pipeline_changes, input.arguments, context),
             do: save(input.arguments, context)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action([
             :check_pipeline_changes,
             :rename_in_pipelines,
             :replace_in_pipelines,
             :extract_pipeline,
             :inline_pipeline
           ]) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer, :log_viewer]}
    end

    policy action(:save_pipeline_changes) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end

    policy action(:create_pipeline_tests_from_traffic) do
      authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
    end
  end

  @doc false
  def rename(arguments, context) do
    with {:ok, plan} <- PipelineRename.plan(arguments, context),
         {:ok, checked} <-
           PipelineChangeSet.check(plan.changes, context, stub_renames: plan.stub_renames) do
      {:ok,
       checked
       |> Map.merge(%{places: plan.places, saved: false})
       |> put_unless_empty(:left, plan.left)
       |> put_unless_empty(:notes, plan.notes)
       |> Map.put(:next, "save_pipeline_changes with rename: these arguments saves it")}
    end
  end

  @doc false
  def replace(arguments, context) do
    with {:ok, plan} <- PipelineReplace.plan(arguments, context),
         {:ok, checked} <- PipelineChangeSet.check(plan.changes, context) do
      lines = Map.new(plan.pipelines, &{&1.pipeline, &1.lines_changed})

      {:ok,
       checked
       |> Map.update!(:pipelines, fn rows ->
         Enum.map(rows, &Map.put(&1, :lines_changed, Map.get(lines, &1.pipeline)))
       end)
       |> Map.merge(%{saved: false})
       |> Map.put(:next, "save_pipeline_changes with replace: these arguments saves it")}
    end
  end

  @doc false
  def check(arguments, context) do
    replay = [replay: arguments[:replay]]

    case {arguments[:changes], arguments[:undo], arguments[:lint_fixes]} do
      {changes, nil, nil} when is_list(changes) and changes != [] ->
        PipelineChangeSet.check(changes, context, replay)

      {nil, undo, nil} when is_map(undo) ->
        preview(PipelineUndo.plan(undo, context), context, "undo", replay)

      {nil, nil, fixes} when is_list(fixes) ->
        preview(PipelineLintFix.plan(fixes, context), context, "lint_fixes", replay)

      _other ->
        {:error, "Give one of changes, undo or lint_fixes"}
    end
  end

  @doc false
  def extract(arguments, context),
    do: preview(PipelineExtract.plan_extract(arguments, context), context, "extract")

  @doc false
  def inline(arguments, context),
    do: preview(PipelineExtract.plan_inline(arguments, context), context, "inline")

  defp preview(plan, context, key, opts \\ [])

  defp preview({:ok, plan}, context, key, opts) do
    with {:ok, checked} <-
           PipelineChangeSet.check(plan.changes, context, stub_opts(plan) ++ opts) do
      {:ok,
       checked
       |> Map.put(:saved, false)
       |> put_unless_empty(:notes, plan.notes)
       |> Map.put(:next, "save_pipeline_changes with #{key}: these arguments saves it")}
    end
  end

  defp preview(error, _context, _key, _opts), do: error

  defp stub_opts(plan),
    do: [
      stub_updates: Map.get(plan, :stub_updates, []),
      stub_deletes: Map.get(plan, :stub_deletes, [])
    ]

  @doc false
  def save(arguments, context) do
    opts = [
      allow_failing_tests: arguments[:allow_failing_tests] == true,
      force: arguments[:force] == true
    ]

    given =
      for key <- [:changes, :rename, :replace, :extract, :inline, :undo, :lint_fixes],
          arguments[key] not in [nil, []],
          do: key

    case given do
      [:changes] ->
        PipelineChangeSet.save(arguments.changes, context, opts)

      [:rename] ->
        with {:ok, plan} <- PipelineRename.plan(atomize(arguments.rename, rename_keys()), context) do
          PipelineChangeSet.save(plan.changes, context, [stub_renames: plan.stub_renames] ++ opts)
        end

      [:replace] ->
        with {:ok, plan} <-
               PipelineReplace.plan(atomize(arguments.replace, replace_keys()), context) do
          PipelineChangeSet.save(plan.changes, context, opts)
        end

      [:extract] ->
        with {:ok, plan} <-
               PipelineExtract.plan_extract(atomize(arguments.extract, extract_keys()), context) do
          PipelineChangeSet.save(plan.changes, context, stub_opts(plan) ++ opts)
        end

      [:inline] ->
        with {:ok, plan} <-
               PipelineExtract.plan_inline(atomize(arguments.inline, inline_keys()), context) do
          PipelineChangeSet.save(plan.changes, context, stub_opts(plan) ++ opts)
        end

      [:undo] ->
        with {:ok, plan} <- PipelineUndo.plan(arguments.undo, context) do
          PipelineChangeSet.save(plan.changes, context, stub_opts(plan) ++ opts)
        end

      [:lint_fixes] ->
        with {:ok, plan} <- PipelineLintFix.plan(arguments.lint_fixes, context) do
          PipelineChangeSet.save(plan.changes, context, stub_opts(plan) ++ opts)
        end

      _none_or_more ->
        {:error,
         "Give exactly one of changes, rename, replace, extract, inline, undo or lint_fixes"}
    end
  end

  defp rename_keys, do: [:kind, :name, :new_name, :pipeline, :step, :output]

  defp extract_keys, do: [:pipeline, :steps, :name, :call_step]
  defp inline_keys, do: [:pipeline, :step, :delete_callee]

  defp replace_keys,
    do: [:pattern, :replacement, :literal, :case_sensitive, :pipeline, :private, :enabled]

  # The nested arguments arrive as JSON objects: string keys, the known
  # ones taken.
  defp atomize(map, keys) when is_map(map) do
    for key <- keys,
        value = Map.get(map, key, Map.get(map, Atom.to_string(key))),
        not is_nil(value),
        into: %{},
        do: {key, value}
  end

  defp put_unless_empty(map, _key, []), do: map
  defp put_unless_empty(map, key, value), do: Map.put(map, key, value)
end
