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
  themselves is what the rows may show: the tenant's masking lists, for
  every viewer (one `MaskingAccess` lets see unmasked values too), and its
  redaction settings (`DataRedactor`). The draft's stored form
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

  require Logger

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.ContextDeclarations
  alias AlterneraProxy.Pipelines.ContextRefs
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Nesting
  alias AlterneraProxy.Pipelines.PreviewInputs
  alias AlterneraProxy.Pipelines.Private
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

  # "Run as a call": always for a private pipeline (`Pipelines.Private`),
  # which only a call can run; else as the user set it, else on when the
  # pipeline declares parameters (off when it only reads inputs).
  defp preview_as_call?(assigns) do
    case if(private_draft?(assigns), do: true, else: assigns.preview_as_call) do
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
  The values typed over the recorded inputs (`inputs[start|inner]` as
  the Inputs form posts them), group => name => text: those that differ
  from the recorded text.
  """
  def posted_input_edits(inputs, params) do
    Map.new([:start, :inner], fn group ->
      recorded = Map.new(Map.fetch!(inputs, group), &{&1.name, PreviewInputs.text(&1.value)})
      typed = Map.get(params, Atom.to_string(group), %{})

      kept =
        for {name, text} <- typed,
            Map.has_key?(recorded, name),
            text != Map.fetch!(recorded, name),
            into: %{},
            do: {name, text}

      {group, kept}
    end)
  end

  @doc """
  The Parameters group's fields as posted (`inputs[call]`), name => text:
  those that differ from the value the field started from.
  """
  def posted_parameter_edits(fields, typed) do
    started = Map.new(fields, &{&1.name, field_text(&1)})

    for {name, text} <- typed,
        is_binary(text),
        Map.has_key?(started, name),
        text != Map.fetch!(started, name),
        into: %{},
        do: {name, text}
  end

  @doc """
  The Context group's rows as posted (`inputs[context][<index>][name |
  value]`), in their order; the group's fields are all in the form, so
  a change event carries every row.
  """
  def posted_context(submitted) do
    submitted
    |> Enum.flat_map(fn {index, fields} ->
      case {Integer.parse(to_string(index)), fields} do
        {{at, ""}, %{} = fields} ->
          row = %{
            "name" => posted_text(fields["name"]),
            "value" => posted_text(fields["value"])
          }

          [{at, row}]

        _other ->
          Logger.warning("Pipeline preview ignored context fields #{inspect(index)}")
          []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp posted_text(value) when is_binary(value), do: value
  defp posted_text(_value), do: ""

  @doc """
  The sampling control as posted (`PreviewPanel`'s `sampling[…]`): a
  count or a size that is not a whole one in range keeps the value before
  it. The size goes up to the 16 MiB a call from the preview keeps.
  """
  def posted_sampling(sampling, params) do
    %{
      enabled: Map.get(params, "enabled") == "true",
      max_items: whole(params["max_items"], 1, 10_000, sampling.max_items),
      max_kb: whole(params["max_kb"], 1, 16_384, sampling.max_kb)
    }
  end

  defp whole(value, min, max, fallback) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n >= min and n <= max -> n
      _other -> fallback
    end
  end

  defp whole(_value, _min, _max, fallback), do: fallback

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

    if (fields != [] and preview_as_call?(assigns)) or private_draft?(assigns),
      do: call_texts(fields, assigns.preview_parameter_edits)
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

      # A row still holding a masked value's token runs as recorded.
      raw = PreviewSetup.raw_context(assigns.preview_inputs, assigns.tenant_id)

      for %{"name" => name, "value" => value} <- rows,
          name = String.trim(name),
          CallInputs.name?(name),
          value != "",
          value = Map.get(PreviewSetup.unmask_context(%{name => value}, raw), name),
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
    # Masked for every viewer, one who may see unmasked values too.
    scope = assigns.tenant_id

    inputs
    |> input_group_rows(edits, assigns.tenant_id, scope)
    |> Map.merge(%{
      parameters: preview_parameter_rows(assigns, scope),
      context: preview_context_group(assigns)
    })
  end

  @doc """
  The recorded inputs as the preview panel lists them, without the
  Parameters and Context groups (`preview_input_rows/1` adds the
  editor's; the flow view its own, `FlowInputs`): `%{rows, ran?,
  recorded, way_in, scope}`, each row with its text masked for `scope`,
  whether it can be typed over, the text typed (`edits`, group => name =>
  text) and whether it reads back.
  """
  def input_group_rows(inputs, edits, tenant_id, scope) do
    # A recorded variable written from a response header is masked as that
    # header (`PreviewInputs`' `marks`), and so cannot be typed over.
    marks = Map.get(inputs, :marks, %{})

    rows =
      for group <- [:start, :inner], input <- Map.fetch!(inputs, group) do
        recorded_text = PreviewInputs.text(input.value)

        shown =
          input.name
          |> then(&StepVars.shown(%{&1 => input.value}, tenant_id, scope, marks))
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
      recorded: recorded_output_rows(inputs, tenant_id, scope, marks),
      # The outer pipelines' recorded request side, and the scope its
      # variables and URLs are masked under (`step_outcomes/1`).
      way_in: Map.get(inputs, :way_in, []),
      scope: scope
    }
  end

  # What the exchange ended with on the recording (`PreviewInputs`'
  # `final`), as the Outputs block sets it beside the preview's: an inner
  # parameter's value by its own name, masked as a variable of that name
  # is, and as the header it was written from (`StepVars.outer_marks/1`),
  # as `Preview.mask/2` masks the preview's.
  defp recorded_output_rows(inputs, tenant_id, scope, marks) do
    for input <- Map.get(inputs, :final, []) do
      outer? = Map.has_key?(input, :outer)
      name = if outer?, do: input.outer, else: input.name

      text =
        if name,
          do:
            %{name => input.value}
            |> StepVars.shown(
              tenant_id,
              scope,
              if(outer?, do: StepVars.outer_marks(marks), else: marks)
            )
            |> Map.fetch!(name)

      %{kind: if(outer?, do: :outer, else: :var), name: name, state: input.state, text: text}
    end
  end

  # The Parameters group (`PreviewPanel.inputs/1`): nil for a pipeline
  # nothing can call (it declares nothing and its steps read no input).
  defp preview_parameter_rows(assigns, scope) do
    fields = assigns.preview_parameters

    fields
    |> parameter_rows(
      assigns.preview_parameter_edits,
      preview_as_call?(assigns),
      masked_parameters(fields, assigns.preview_inputs, assigns.tenant_id, scope)
    )
    |> lock_call(private_draft?(assigns))
  end

  @doc """
  The parameter fields a viewer with `scope` is shown masked, name =>
  the text shown (`StepVars.shown/4`, with the exchange's header marks, as
  the variables beside them): they cannot be typed over, and run with
  the value recorded.
  """
  def masked_parameters(fields, inputs, tenant_id, scope) do
    values =
      for %{value: value} = field <- fields, not is_nil(value), into: %{}, do: {field.name, value}

    values
    |> StepVars.shown(tenant_id, scope, Map.get(inputs, :marks, %{}))
    |> Enum.reject(fn {name, text} -> text == PreviewInputs.text(Map.fetch!(values, name)) end)
    |> Map.new()
  end

  @doc """
  The Parameters group as the preview panel lists it: each field's text
  (typed in `edits`, else what it started from; as shown for those in
  `masked`, `masked_parameters/4`) and whether it was typed, and whether
  the preview runs as a call; nil without fields.
  """
  def parameter_rows(fields, edits, as_call?, masked \\ %{})

  def parameter_rows([], _edits, _as_call?, _masked), do: nil

  def parameter_rows(fields, edits, as_call?, masked) do
    rows =
      for field <- fields do
        field
        |> Map.take([:name, :required?, :type, :description, :source])
        |> Map.merge(%{
          text: Map.get_lazy(masked, field.name, fn -> parameter_text(field, edits) end),
          edited?: not Map.has_key?(masked, field.name) and Map.has_key?(edits, field.name),
          masked?: Map.has_key?(masked, field.name)
        })
      end

    %{as_call?: as_call?, rows: rows}
  end

  @doc """
  What a caller passes when previewed as a call: the fields that have a
  value, as the text shown (typed, else what they started from).
  """
  def call_texts(fields, edits) do
    fields
    |> Enum.map(&{&1.name, parameter_text(&1, edits)})
    |> Enum.reject(fn {_name, text} -> text == "" end)
    |> Map.new()
  end

  @doc """
  The Parameters group of a private pipeline (`Pipelines.Private`), which
  only a call runs: "Run as a call" is on and cannot be switched off
  (`locked?`). Any other group gets `locked?: false`; nil stays nil.
  """
  def lock_call(nil, _private?), do: nil
  def lock_call(rows, true), do: Map.merge(rows, %{as_call?: true, locked?: true})
  def lock_call(rows, false), do: Map.put(rows, :locked?, false)

  # Whether the pipeline, as the editor holds it, is private: the Private
  # switch the form holds, saved or not.
  defp private_draft?(assigns) do
    case assigns[:form] do
      %{} = form -> form[:private].value in [true, "true"]
      nil -> Private.private?(assigns.pipeline)
    end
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
