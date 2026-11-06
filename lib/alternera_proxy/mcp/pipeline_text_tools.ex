defmodule AlterneraProxy.Mcp.PipelineTextTools do
  @moduledoc """
  A pipeline as YAML text through MCP: `get_pipeline_text` and
  `save_pipeline_text` (`Mcp.PipelinesTools`), the text the flow's Text
  layout shows (`ExportImport.PipelineText`).

  The text is the whole pipeline, so a model reads it in one piece, much
  smaller than the JSON of `get_pipeline`, and writes it back whole: the
  edit format a small model gets right most often. A save reads the text
  (a line it cannot read is refused with its number), checks it as a save
  would (`Pipelines.Validation`, each error on the line of the step or
  field it is about) and only then hands the fields to `create_pipeline`
  or `update_pipeline`, so the policies, the draft guard and the
  `expected_updated_at` check are theirs.

  A list the text leaves out is saved empty and `private` false, as the
  Text layout reads it; a scalar field left out (a description, a
  deadline) keeps its stored value on an update.
  """

  require Logger

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.Validation

  @doc "`get_pipeline_text`: the pipeline `pipeline_id` as text, with its `updated_at`."
  @spec get(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def get(arguments, context) do
    with {:ok, pipeline} <- stored(arguments[:pipeline_id], context) do
      ids_to_names = context |> pipelines() |> Map.new(&{to_string(&1.id), &1.name})

      text =
        pipeline
        |> Map.from_struct()
        |> PipelineText.render(ids_to_names)

      {:ok, %{pipeline_id: pipeline.id, updated_at: pipeline.updated_at, text: text}}
    end
  end

  @doc """
  `check_pipeline_text`: the text read and checked as a save over
  `pipeline_id` (or of a new pipeline) would check it; nothing is saved.
  """
  @spec check(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def check(arguments, context) do
    with {:ok, _fields, warnings} <- read_and_check(arguments, context),
         do: {:ok, %{valid: true, warnings: warnings}}
  end

  @doc """
  `save_pipeline_text`: the text read, checked and saved, as a new
  pipeline or over `pipeline_id`.
  """
  @spec save(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def save(arguments, context) do
    with {:ok, fields, _warnings} <- read_and_check(arguments, context),
         do: write(fields, arguments, context)
  end

  @doc """
  `preview_pipeline`'s arguments with `text` read into the fields it
  holds, keyed as the action's own arguments; a field given beside the
  text gives way to it. Without `text`, the arguments as they came.
  """
  @spec preview_arguments(map(), map()) :: {:ok, map()} | {:error, String.t()}
  def preview_arguments(%{text: text} = arguments, context) when is_binary(text) do
    names = context |> pipelines() |> Map.new(&{&1.name, to_string(&1.id)})

    with {:ok, fields} <- read(text, names, "previewed") do
      given =
        for {key, value} <- fields,
            not is_nil(value),
            into: %{},
            do: {String.to_existing_atom(key), value}

      {:ok, arguments |> Map.delete(:text) |> Map.merge(given)}
    end
  end

  def preview_arguments(arguments, _context), do: {:ok, arguments}

  @doc """
  A draft's `document` (`Editing.Document`) as text, its Call targets by
  name.
  """
  @spec render_document(map(), map()) :: String.t()
  def render_document(document, context) do
    ids_to_names = context |> pipelines() |> Map.new(&{to_string(&1.id), &1.name})

    document
    |> Document.to_stored()
    |> PipelineText.render(ids_to_names)
  end

  @doc """
  `text` read and checked as a save over `pipeline_id` (nil: a new
  pipeline) would check it, for `apply_editing_text`: `{:ok, fields,
  warnings}`, or the reason, each problem on its line, saying nothing was
  changed.
  """
  @spec read_for_draft(String.t(), String.t() | nil, map()) ::
          {:ok, map(), [String.t()]} | {:error, String.t()}
  def read_for_draft(text, pipeline_id, context),
    do: read_and_check(%{text: text, pipeline_id: pipeline_id}, context, "changed")

  defp read_and_check(arguments, context, done \\ "saved") do
    text = arguments[:text] || ""
    names = context |> pipelines() |> Map.new(&{&1.name, to_string(&1.id)})

    with {:ok, stored} <- stored_or_new(arguments[:pipeline_id], context),
         {:ok, fields} <- read(text, names, done),
         {:ok, warnings} <- save_check(text, fields, stored, context, done),
         do: {:ok, fields, warnings}
  end

  defp read(text, names, done) do
    case PipelineText.parse(text, names) do
      {:ok, fields} ->
        {:ok, fields}

      {:error, diagnostics} ->
        {:error,
         "The text does not read as a pipeline; nothing was #{done}.\n" <> lines(diagnostics)}
    end
  end

  defp save_check(text, fields, stored, context, done) do
    result =
      fields
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
      |> Validation.validate(
        tenant_id: context.tenant,
        pipeline: stored,
        actor: Map.get(context, :actor)
      )

    diagnostics = PipelineText.diagnostics(text, result)
    warnings = for %{severity: "warning", message: message} <- diagnostics, do: message

    if result.valid do
      {:ok, warnings}
    else
      errors = Enum.filter(diagnostics, &(&1.severity == "error"))

      {:error,
       "The pipeline does not pass the save check; nothing was #{done}.\n" <> lines(errors)}
    end
  end

  defp write(fields, arguments, context) do
    {action, input} =
      case arguments[:pipeline_id] do
        nil ->
          {:create_pipeline, fields}

        id ->
          {:update_pipeline,
           fields
           |> Map.put("pipeline_id", id)
           |> Map.put("expected_updated_at", arguments[:expected_updated_at])
           |> Map.put("force", arguments[:force])}
      end

    PipelinesTools
    |> Ash.ActionInput.for_action(
      action,
      Map.reject(input, fn {_key, value} -> is_nil(value) end),
      actor: Map.get(context, :actor),
      tenant: context.tenant
    )
    |> Ash.run_action()
    |> case do
      {:ok, pipeline} ->
        {:ok,
         %{
           saved: true,
           pipeline_id: pipeline.id,
           name: pipeline.name,
           updated_at: pipeline.updated_at,
           warnings: pipeline.warnings
         }}

      {:error, error} ->
        Logger.warning("save_pipeline_text: #{action} refused the text: #{inspect(error)}")
        {:error, error_message(error)}
    end
  end

  defp error_message(%{errors: [%{error: message} | _]}) when is_binary(message), do: message
  defp error_message(error) when is_exception(error), do: Exception.message(error)
  defp error_message(error), do: inspect(error)

  defp lines(diagnostics),
    do: Enum.map_join(diagnostics, "\n", &"line #{&1.line}: #{&1.message}")

  defp stored_or_new(nil, _context), do: {:ok, nil}
  defp stored_or_new(id, context), do: stored(id, context)

  defp stored(nil, _context), do: {:error, "pipeline_id is required"}

  defp stored(id, context) do
    case Ash.get(Pipeline, id, actor: Map.get(context, :actor), tenant: context.tenant) do
      {:ok, pipeline} ->
        {:ok, pipeline}

      {:error, error} ->
        ErrorLog.log("read pipeline #{id} for its text", error)
        {:error, "Pipeline #{id} not found"}
    end
  end

  # The tenant's pipelines, for the names a Call step writes and reads.
  defp pipelines(context) do
    Pipeline
    |> Ash.Query.select([:id, :name])
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, pipelines} ->
        pipelines

      {:error, error} ->
        ErrorLog.log("list pipelines for a pipeline's text", error)
        []
    end
  end
end
