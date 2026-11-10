defmodule AlterneraProxy.Mcp.PipelineLintFix do
  @moduledoc """
  The change set that applies `lint_pipelines` findings' fixes
  (`save_pipeline_changes` and `check_pipeline_changes` with
  `lint_fixes`): each `fix` as a finding carried it.

  The fixes are matched against a lint run now, on the stored pipelines,
  so one that no longer applies (the private pipeline is called again,
  the input is read) is refused, naming it, and nothing is fixed. Then:

    * `unused_private`: the pipeline is deleted (a change set refuses that
      while a pipeline calls it);
    * `unused_parameter`: the input's declaration is dropped from the
      pipeline's parameters;
    * `stale_mock`: the mock is deleted (it answers nothing).
  """

  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Mcp.PipelineExploreTools
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Explore
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTestStub

  @fixable ~w(unused_private unused_parameter stale_mock)

  @doc """
  `{:ok, %{changes, stub_deletes, notes}}` for `fixes`, or `{:error,
  message}`.
  """
  @spec plan([map()], map()) :: {:ok, map()} | {:error, String.t()}
  def plan(fixes, context) when is_list(fixes) and fixes != [] do
    fixes = Enum.map(fixes, &normalize/1)

    with :ok <- fixable(fixes),
         {:ok, current} <- current_fixes(fixes, context),
         :ok <- still_apply(fixes, current),
         {:ok, pipelines} <- read_pipelines(context),
         {:ok, changes} <- changes(fixes, pipelines),
         {:ok, stubs} <- stubs(fixes, context) do
      {:ok,
       %{
         changes: changes,
         stub_deletes: stubs,
         notes: if(stubs == [], do: [], else: ["Deleted mocks do not come back with an undo."])
       }}
    end
  end

  def plan(_fixes, _context),
    do: {:error, "Give lint_fixes: the fix of each lint_pipelines finding to apply"}

  defp normalize(fix) when is_map(fix),
    do: for(key <- [:check, :pipeline, :name, :mock_id], into: %{}, do: {key, field(fix, key)})

  defp normalize(_fix), do: %{}

  defp fixable(fixes) do
    case Enum.reject(fixes, &(&1.check in @fixable)) do
      [] -> :ok
      other -> {:error, "Not a fix lint gives: #{inspect(other)}"}
    end
  end

  defp current_fixes(fixes, context) do
    checks = fixes |> Enum.map(& &1.check) |> Enum.uniq()

    case PipelineExploreTools.lint(%{checks: checks}, context) do
      {:ok, %{findings: findings}} ->
        {:ok, for(%{fix: fix} <- findings, do: normalize(fix))}

      {:error, message} ->
        {:error, "Lint could not run: #{message}"}
    end
  end

  defp still_apply(fixes, current) do
    case Enum.reject(fixes, &(&1 in current)) do
      [] ->
        :ok

      gone ->
        {:error,
         "These fixes no longer apply (run lint_pipelines again): " <>
           Enum.map_join(gone, "; ", &describe/1) <> ". Nothing was fixed."}
    end
  end

  defp describe(%{check: check, pipeline: pipeline} = fix),
    do:
      "#{check} #{pipeline}#{if fix.name, do: " #{fix.name}"}#{if fix.mock_id, do: " mock #{fix.mock_id}"}"

  defp changes(fixes, pipelines) do
    names = Map.new(pipelines, &{to_string(&1.id), &1.name})

    deletes =
      for %{check: "unused_private", pipeline: name} <- fixes, do: %{pipeline: name, delete: true}

    dropped =
      fixes
      |> Enum.filter(&(&1.check == "unused_parameter"))
      |> Enum.group_by(& &1.pipeline, & &1.name)
      |> Enum.map(fn {name, inputs} ->
        with {:ok, stored} <- Explore.find_pipeline(pipelines, name) do
          kept =
            Enum.reject(List.wrap(stored.parameters), fn entry ->
              Declarations.kind(entry) == "input" and field(entry, :name) in inputs
            end)

          {:ok,
           %{
             pipeline: to_string(stored.id),
             text:
               PipelineText.render(Map.put(Map.from_struct(stored), :parameters, kept), names),
             expected_updated_at: stored.updated_at
           }}
        end
      end)

    case for({:error, message} <- dropped, do: message) do
      [] -> {:ok, deletes ++ for({:ok, change} <- dropped, do: change)}
      errors -> {:error, Enum.join(errors, "\n")}
    end
  end

  defp stubs(fixes, context) do
    case for(%{check: "stale_mock", mock_id: id} <- fixes, is_binary(id), do: id) do
      [] ->
        {:ok, []}

      ids ->
        PipelineTestStub
        |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
        |> case do
          {:ok, stubs} ->
            {:ok, Enum.filter(stubs, &(to_string(&1.id) in ids))}

          {:error, error} ->
            ErrorLog.log("read the mocks a lint fix deletes", error)
            {:error, "The test mocks could not be read"}
        end
    end
  end

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))

  defp read_pipelines(context) do
    case Ash.read(Pipeline, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        ErrorLog.log("read the pipelines a lint fix changes", error)
        {:error, "Could not read the pipelines: #{inspect(error)}"}
    end
  end
end
