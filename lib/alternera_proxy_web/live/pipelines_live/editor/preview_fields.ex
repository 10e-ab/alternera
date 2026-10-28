defmodule AlterneraProxyWeb.PipelinesLive.Editor.PreviewFields do
  @moduledoc """
  What the pipeline editor's preview (`PreviewPanel`) is given and runs
  with, worked out from the editor's assigns (`PipelinesLive.Editor`):

    * the input groups `PreviewPanel.inputs/1` lists, the recorded inputs
      (`preview_input_rows/1`) with the Parameters and Context groups;
    * what a run is passed (`Preview`'s `:inputs`): a caller's values
      (`preview_call/1`) and the context the pipelines around this one
      would have written (`preview_context_values/1`, from
      `preview_context_rows/1`);
    * the pipeline as `PreviewInputs.load_parameters/4` reads it
      (`call_preview_pipeline/1`), the variables the steps read
      (`var_refs/1`) and the step descriptions (`preview_descriptions/1`).

  No socket: the editor reads the exchange and the executions, keeps what
  the user types, and passes its assigns in. What these functions read
  themselves is what the rows may show: the viewer's masking access
  (`MaskingAccess.scope/2`, which reads the viewer's membership) and the
  tenant's redaction settings (`DataRedactor`). The draft's stored form
  (`stored_sections/1`, `stored_parameters/1`, `context_names/1`,
  `node_info/2`, `nesting_subject/3`) they read from `Editor.Draft`.

  ## The Context group

  The preview's **Context** group (`#pipeline-preview-context`) holds the
  values the pipelines around this one would have written, name and value
  rows (`inputs[context][<index>][name|value]`) passed to the run as
  `inputs.context`. It starts from the names the wrappers around this
  pipeline declare and the names its steps read, less the ones it declares
  itself, each with the value an outer pipeline wrote on the previewed
  exchange when that was recorded whole and is shown unmasked, else empty.
  An empty value passes nothing; a value is converted to the type its
  wrapper declares it with.
  """

  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxy.Pipelines.VarRefs
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.EditorTree
  alias AlterneraProxyWeb.PipelinesLive.PreviewSetup

  @doc """
  The variables the steps read (`VarRefs.reads/1`), and those of them no
  step of this pipeline (as the editor holds it) writes: a pipeline's
  variables are its own (spec 063 S3, E8), so nothing else sets them.
  """
  def var_refs(assigns) do
    stored = Draft.stored_sections(assigns.sections)
    reads = VarRefs.reads(stored)
    known = stored |> VarRefs.writes() |> MapSet.new()

    %{reads: reads, unknown: Enum.reject(reads, &MapSet.member?(known, &1))}
  end

  @doc """
  The pipeline as `PreviewInputs.load_parameters/4` reads it: its id, the
  declaration as saved and the steps as stored.
  """
  def call_preview_pipeline(assigns) do
    stored = Draft.stored_sections(assigns.sections)

    Flow.keys()
    |> Map.new(&{&1, Map.get(stored, Atom.to_string(&1), [])})
    |> Map.put(:id, assigns.pipeline.id)
    |> Map.put(:parameters, Draft.stored_parameters(Map.get(assigns.pipeline, :parameters)))
  end

  # "Run as a call": as the user set it, else on when the pipeline
  # declares parameters (off when it only reads inputs).
  defp preview_as_call?(assigns) do
    case assigns.preview_as_call do
      nil -> (Map.get(assigns.pipeline, :parameters) || []) != []
      set -> set
    end
  end

  # The parameters' text as the fields show it: typed, else the value
  # they started from (`PreviewInputs.text/1`), "" for none.
  defp parameter_text(field, edits) do
    Map.get_lazy(edits, field.name, fn -> field_text(field) end)
  end

  @doc """
  A field's starting value as its text (`PreviewInputs.text/1`), "" for
  none: what a Parameters field shows until it is typed over.
  """
  def field_text(%{value: nil}), do: ""
  def field_text(%{value: value}), do: PreviewInputs.text(value)

  @doc """
  What a caller passes (`Preview`'s `:inputs` `call`): the fields that
  have a value, as the text typed; binding converts them. None while
  "Run as a call" is off or the pipeline cannot be called.
  """
  def preview_call(assigns) do
    fields = assigns.preview_parameters

    if fields != [] and preview_as_call?(assigns) do
      fields
      |> Enum.map(&{&1.name, parameter_text(&1, assigns.preview_parameter_edits)})
      |> Enum.reject(fn {_name, text} -> text == "" end)
      |> Map.new()
    end
  end

  @doc """
  The Context group's rows: as the user left them, else the names the
  wrappers around this pipeline declare and the names its steps read,
  less those it declares itself, each with its recorded value.
  """
  def preview_context_rows(%{preview_context: rows}) when is_list(rows), do: rows

  def preview_context_rows(assigns) do
    recorded = recorded_context(assigns)

    for name <- preview_context_names(assigns),
        do: %{"name" => name, "value" => Map.get(recorded, name, "")}
  end

  defp preview_context_names(assigns) do
    stored = Draft.stored_sections(assigns.sections)
    own = Draft.context_names(Map.get(assigns.pipeline, :context) || [])

    wrapper_names =
      assigns
      |> preview_context_wrappers(stored)
      |> Enum.flat_map(& &1.context)

    (wrapper_names ++ ContextRefs.reads(stored))
    |> Enum.uniq()
    |> Enum.reject(&(&1 in own))
  end

  defp preview_context_wrappers(assigns, stored) do
    subject = Draft.nesting_subject(assigns.pipeline, stored, assigns.form)
    Nesting.wrappers(subject, Map.get(assigns, :nesting_pipelines) || [])
  end

  # The context the outer pipelines wrote on the previewed exchange, as
  # recorded and shown to the viewer (`PreviewSetup.recorded_context/3`).
  defp recorded_context(assigns),
    do:
      PreviewSetup.recorded_context(
        assigns.preview_inputs,
        assigns.current_user,
        assigns.tenant_id
      )

  @doc """
  What the preview runs with as `inputs.context` (name => value): the
  rows with a valid name and a value, each converted to the type the
  wrapper declaring it gives it (as typed when it does not convert).
  """
  def preview_context_values(assigns) do
    rows = preview_context_rows(assigns)

    if rows == [] do
      %{}
    else
      stored = Draft.stored_sections(assigns.sections)

      declared =
        assigns
        |> preview_context_wrappers(stored)
        |> Enum.flat_map(&(Map.get(&1.pipeline, :context) || []))

      for %{"name" => name, "value" => value} <- rows,
          name = String.trim(name),
          CallInputs.name?(name),
          value != "",
          into: %{},
          do: {name, preview_context_value(value, ContextDeclarations.type_of(declared, name))}
    end
  end

  defp preview_context_value(text, nil), do: text

  defp preview_context_value(text, type) do
    case ContextDeclarations.convert(text, type) do
      {:ok, value} -> value
      :error -> text
    end
  end

  # The Context group as the preview panel lists it (`PreviewPanel.inputs/1`):
  # nil while there is nothing to fill (no row, and no wrapper declares a
  # name nor do the steps read one).
  defp preview_context_group(assigns) do
    rows = preview_context_rows(assigns)

    if rows == [] and (is_nil(assigns.preview_context) or preview_context_names(assigns) == []),
      do: nil,
      else: %{
        rows: Enum.map(rows, &%{name: &1["name"], value: &1["value"]}),
        edited?: not is_nil(assigns.preview_context)
      }
  end

  @doc """
  The inputs as the preview panel lists them (`PreviewPanel.inputs/1`):
  each with its text masked for the viewer, whether it can be typed over
  (recorded whole and shown unmasked), the text typed and whether it
  reads back.
  """
  def preview_input_rows(assigns) do
    %{preview_inputs: inputs, preview_input_edits: edits} = assigns
    scope = MaskingAccess.scope(assigns.current_user, assigns.tenant_id)
    # A recorded variable written from a response header is masked as that
    # header (`PreviewInputs`' `marks`), and so cannot be typed over.
    marks = Map.get(inputs, :marks, %{})

    rows =
      for group <- [:start, :inner], input <- Map.fetch!(inputs, group) do
        recorded_text = PreviewInputs.text(input.value)

        shown =
          input.name
          |> then(&StepVars.shown(%{&1 => input.value}, assigns.tenant_id, scope, marks))
          |> Map.fetch!(input.name)

        editable? = input.state == :ok and shown == recorded_text
        typed = get_in(edits, [group, input.name])

        %{
          group: group,
          name: input.name,
          state: input.state,
          editable?: editable?,
          masked?: input.state == :ok and not editable?,
          by: Map.get(input, :by),
          text: if(editable?, do: typed || recorded_text, else: shown),
          edited?: editable? and typed != nil,
          invalid?:
            editable? and typed != nil and PreviewInputs.parse(typed, input.value) == :error
        }
      end

    %{
      rows: rows,
      ran?: inputs.ran?,
      parameters: preview_parameter_rows(assigns),
      context: preview_context_group(assigns),
      recorded: recorded_output_rows(inputs, assigns.tenant_id, scope, marks),
      # The outer pipelines' recorded request side, and the scope its
      # variables and URLs are masked under (`step_outcomes/1`).
      way_in: Map.get(inputs, :way_in, []),
      scope: scope
    }
  end

  # What the exchange ended with on the recording (`PreviewInputs`'
  # `final`), as the Outputs block sets it beside the preview's: an inner
  # parameter's value by its own name, masked as a variable of that name
  # is (as `Preview.mask/2` masks the preview's).
  defp recorded_output_rows(inputs, tenant_id, scope, marks) do
    for input <- Map.get(inputs, :final, []) do
      outer? = Map.has_key?(input, :outer)
      name = if outer?, do: input.outer, else: input.name

      text =
        if name,
          do:
            %{name => input.value}
            |> StepVars.shown(tenant_id, scope, if(outer?, do: %{}, else: marks))
            |> Map.fetch!(name)

      %{kind: if(outer?, do: :outer, else: :var), name: name, state: input.state, text: text}
    end
  end

  # The Parameters group (`PreviewPanel.inputs/1`): nil for a pipeline
  # nothing can call (it declares nothing and its steps read no input).
  defp preview_parameter_rows(%{preview_parameters: []}), do: nil

  defp preview_parameter_rows(assigns) do
    edits = assigns.preview_parameter_edits

    rows =
      for field <- assigns.preview_parameters do
        field
        |> Map.take([:name, :required?, :type, :description, :source])
        |> Map.merge(%{
          text: parameter_text(field, edits),
          edited?: Map.has_key?(edits, field.name)
        })
      end

    %{as_call?: preview_as_call?(assigns), rows: rows}
  end

  @doc """
  The step descriptions the preview shows.
  """
  def preview_descriptions(assigns), do: step_descriptions(assigns.sections, assigns.previous)

  # The description of each step by its effective step id, for the
  # preview's step lists (`PipelineExecutionComponents.step_outcomes/1`).
  defp step_descriptions(sections, previous) do
    info = Draft.node_info(sections, previous)

    sections
    |> EditorTree.walk()
    |> Enum.reduce(%{}, fn {node, _list, _index}, acc ->
      description = String.trim(Map.get(node, :description) || "")

      case Map.get(info, node.key) do
        %{id: id} when is_binary(id) and description != "" -> Map.put_new(acc, id, description)
        _without -> acc
      end
    end)
  end
end
