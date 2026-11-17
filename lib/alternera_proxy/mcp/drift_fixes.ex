defmodule AlterneraProxy.Mcp.DriftFixes do
  @moduledoc """
  The drift fixes of an API definition (`ApiDefinitions.DriftFix`) checked
  and saved: what the Fix drifts wizard and the MCP tools call. The fixes
  are made from a report read here, on the saved side, so an option that
  no longer drifts is skipped rather than applied to what moved.

    * `suggest/1` reads the definition's report and its fixes.
    * `check/3` makes the plan of the chosen options and checks it without
      saving: the definition's text before and after with its changed
      lines (`PipelineChangeSet.diff/2`), and the changed pipelines as
      `PipelineChangeSet.check/3` gives them, their tests and their
      callers' run on the changes.
    * `save/4` saves the plan in one transaction, the change set's
      (`PipelineChangeSet.save/3`, tests must pass unless
      `:allow_failing_tests`, an open draft refuses unless `:force`): the
      pipelines, then the definition's new text as its `:also`, so a
      refused definition takes the pipelines back with it. The definition
      is written with `announce: :after_commit`, and announced
      (`ApiDefinitions.saved/1`) once the transaction committed, as the
      change set announces the pipelines. Without a pipeline to change the
      definition is saved on its own. `:expected_updated_at` (the
      definition's) and `:pipelines_updated_at` (`%{id => updated_at}`)
      refuse a save over a definition or a pipeline written since the
      caller read it.

  `context` is the MCP tools' (`tenant`, `actor`).
  """

  require Logger

  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Mcp.PipelineChangeSet
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.ApiDefinitions
  alias AlterneraProxy.Pipelines.ApiDefinitions.Drift
  alias AlterneraProxy.Pipelines.ApiDefinitions.DriftFix
  alias AlterneraProxy.Pipelines.Pipeline

  @log "[Mcp.DriftFixes]"

  @doc "The saved-side report of `definition` and its fixes: `{:ok, report, items}`."
  @spec suggest(map()) :: {:ok, map(), [DriftFix.item()]} | {:error, String.t()}
  def suggest(definition) do
    with {:ok, report} <- Drift.report(definition, side: :saved) do
      {:ok, report, DriftFix.suggest(definition, report)}
    end
  end

  @doc """
  The plan of `ids` checked, nothing saved: `{:ok, %{plan, definition,
  pipelines, pipeline_texts}}`, `definition` nil or `%{before, after,
  diff}`, `pipelines` the change set's check (nil with none), and
  `pipeline_texts` each changed pipeline's whole text before and after
  (`%{id => %{before, after}}`), for a diff with context (the wizard's
  review; the MCP tool returns the change set's changed lines only).
  """
  @spec check(map(), [String.t()], map()) :: {:ok, map()} | {:error, String.t()}
  def check(definition, ids, context) do
    with {:ok, plan} <- plan(definition, ids),
         {:ok, changes} <- changes(plan, context, %{}, before: true),
         {:ok, checked} <- check_pipelines(changes, context) do
      {:ok,
       %{
         plan: plan,
         definition: definition_diff(definition, plan),
         pipelines: checked,
         pipeline_texts: pipeline_texts(changes)
       }}
    else
      {:error, message} = error ->
        Logger.warning("#{@log} the fixes of #{definition.id} were not checked: #{message}")
        error
    end
  end

  # Each changed pipeline's whole text before and after, for the wizard's
  # diff with context (`changes/4` with `before: true`).
  defp pipeline_texts(changes),
    do: Map.new(changes, &{&1.pipeline, %{before: &1.before, after: &1.text}})

  defp check_pipelines([], _context), do: {:ok, nil}
  defp check_pipelines(changes, context), do: PipelineChangeSet.check(changes, context)

  @doc """
  The plan of `ids` saved (see the moduledoc): `{:ok, %{applied, skipped,
  definition, pipelines}}`, `definition` the saved definition or nil,
  `pipelines` the change set's save result or nil.
  """
  @spec save(map(), [String.t()], map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def save(definition, ids, context, opts \\ []) do
    with {:ok, plan} <- plan(definition, ids),
         {:ok, changes} <- changes(plan, context, Keyword.get(opts, :pipelines_updated_at, %{})),
         {:ok, saved, pipelines} <- write(definition, plan.source, changes, context, opts) do
      {:ok,
       %{applied: plan.applied, skipped: plan.skipped, definition: saved, pipelines: pipelines}}
    else
      {:error, message} = error ->
        Logger.warning("#{@log} the fixes of #{definition.id} were not saved: #{message}")
        error
    end
  end

  defp write(_definition, nil, [], _context, _opts), do: {:ok, nil, nil}

  # The definition alone: its own update, announced by its own hook.
  defp write(definition, source, [], context, opts) do
    with {:ok, saved} <- save_definition(definition, source, context, opts, %{}) do
      {:ok, saved, nil}
    end
  end

  defp write(definition, source, changes, context, opts) do
    also = fn ->
      save_definition(definition, source, context, opts, Pipelines.in_transaction_context())
    end

    change_opts =
      opts
      |> Keyword.take([:allow_failing_tests, :force])
      |> then(&if(source, do: Keyword.put(&1, :also, also), else: &1))

    case PipelineChangeSet.save(changes, context, change_opts) do
      {:ok, result} ->
        saved = Map.get(result, :also)

        if saved do
          ApiDefinitions.saved(saved.tenant_id)
          ApiDefinitions.changed(saved.tenant_id, saved.id, :changed)
        end

        {:ok, saved, Map.delete(result, :also)}

      {:error, message} ->
        {:error, "Nothing was saved: #{message}"}
    end
  end

  defp save_definition(definition, source, context, opts, write_context) do
    attrs =
      case Keyword.get(opts, :expected_updated_at) do
        nil -> %{source: source}
        at -> %{source: source, expected_updated_at: at}
      end

    case ApiDefinition.update(definition, attrs,
           actor: Map.get(context, :actor),
           tenant: context.tenant,
           context: write_context
         ) do
      {:ok, saved} ->
        {:ok, saved}

      {:error, error} ->
        ErrorLog.log("save API definition #{definition.id} with its drift fixes", error)
        {:error, "The API definition was not saved: #{ErrorMessage.detailed(error)}"}
    end
  end

  # A fresh report, so the plan is made from what is stored now.
  defp plan(definition, ids) do
    with {:ok, report, _items} <- suggest(definition) do
      DriftFix.plan(definition, report, ids)
    end
  end

  # Each changed pipeline as the change set takes it: its whole text.
  # `before: true` renders each stored text too (`check/3`'s diff); the
  # change set drops that key.
  defp changes(plan, context, seen, opts \\ [])
  defp changes(%{pipelines: []}, _context, _seen, _opts), do: {:ok, []}

  defp changes(plan, context, seen, opts) do
    case Ash.read(Pipeline, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipelines} ->
        names = Map.new(pipelines, &{to_string(&1.id), &1.name})

        {:ok,
         Enum.map(plan.pipelines, fn %{pipeline: stored, changed: changed} ->
           %{
             pipeline: to_string(stored.id),
             before: if(opts[:before], do: PipelineText.render(stored, names)),
             text: PipelineText.render(changed, names),
             expected_updated_at: Map.get(seen, stored.id, Map.get(seen, to_string(stored.id)))
           }
         end)}

      {:error, error} ->
        ErrorLog.log("read the pipelines for the drift fixes", error)
        {:error, "Could not read the pipelines"}
    end
  end

  defp definition_diff(_definition, %{source: nil}), do: nil

  defp definition_diff(definition, %{source: source}) do
    before = definition.source || ""
    %{before: before, after: source, diff: PipelineChangeSet.diff(before, source)}
  end
end
