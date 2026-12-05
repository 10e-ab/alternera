defmodule AlterneraWeb.PipelinesLive.PreviewSetup do
  @moduledoc """
  What a dry run of a pipeline against a recorded exchange runs with
  (`Pipelines.Preview.run/3`, through `PreviewPanel.run/5`), shared by the
  pipeline editor's preview (`PipelinesLive.Editor`) and the flow view's
  Preview (`PipelinesLive.FlowState`), so the two show the same run:

    * the **inputs** read off the exchange's recorded executions
      (`Pipelines.PreviewInputs`): the variables the steps begin with,
      the pipelines placed before this one on the exchange (`outer`),
      whose response side runs after its own, with their recorded
      variables (`outer_vars`), and the header marks the masking needs
      (`marks`);
    * the **recorded outputs** (`Pipelines.ApiActions.recorded_outputs/4`):
      what the steps that reach outside (a Request, a Call's) recorded on
      the exchange, standing in for those with no saved output, so a dry
      run sends nothing;
    * the **sample** a large response body is cut to (`Pipelines.BodySample`).

  The editor adds what only it has on top: the values typed over the
  recorded inputs, the context and a caller's values, its own sampling
  settings, and running a large preview in the background. The copy of a
  linked exchange no longer stored is shared (`linked_copy/4`).
  """

  require Ash.Query
  require Logger

  alias Alternera.Pipelines.ContextDeclarations
  alias Alternera.Pipelines.StepVars

  alias Alternera.Pipelines.ApiActions
  alias Alternera.Pipelines.BodySample
  alias Alternera.Pipelines.ExchangeExecutions
  alias Alternera.Pipelines.ExchangeSnapshot
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Preview
  alias Alternera.Pipelines.PreviewInputs
  alias Alternera.Pipelines.Private
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.PipelinesLive.PreviewPanel

  @typedoc "What `load/5` read for one exchange (`copy_at`: the time of the linked exchange's copy it runs on)."
  @type t :: %{
          exchange_id: String.t(),
          copy_at: DateTime.t() | nil,
          exchange: PreviewPanel.exchange_state(),
          inputs: PreviewInputs.t(),
          recorded_outputs: map(),
          parameters: [PreviewInputs.parameter()],
          copied_executions: [struct()]
        }

  @doc """
  Reads the exchange and what a dry run of `pipeline` (`pipeline/2`'s
  map) needs off it, as `user` in `tenant_id`: once per exchange.

  With `copy?: true` (the exchange the pipeline is connected to) what is no
  longer stored comes from the pipeline's copy: the exchange, and, when
  `executions: []` says none is stored, the executions it recorded
  (`copied_executions`) with the inputs and call outputs they give.
  `exchange:` is the exchange as a read with the same actor already
  returned it (`Pipelines.ExchangeExecutions.load/3`'s `exchange`), which
  is then not read again; `recorded_steps:` likewise the step entries
  `ApiActions.recorded_steps/4` read for the pipeline on the exchange.
  """
  @spec load(String.t(), map(), term(), String.t()) :: t()
  def load(exchange_id, pipeline, user, tenant_id, opts \\ []) do
    {exchange, copy_at} =
      case loaded_exchange(exchange_id, user, tenant_id, opts) do
        :gone ->
          if Keyword.get(opts, :copy?, false),
            do: linked_copy(Map.get(pipeline, :id), exchange_id, user, tenant_id),
            else: {:gone, nil}

        state ->
          {state, nil}
      end

    copy =
      if Keyword.get(opts, :copy?, false) and Keyword.get(opts, :executions) == [],
        do: stored_copy(Map.get(pipeline, :id), exchange_id, user, tenant_id)

    case ExchangeExecutions.from_copy(copy, user, tenant_id) do
      [] ->
        # The inputs and the parameters off one read of the executions.
        {inputs, parameters} =
          PreviewInputs.load_with_parameters(
            exchange_id,
            pipeline.id,
            pipeline.priority,
            call_pipeline(pipeline),
            user,
            tenant_id
          )

        %{
          exchange_id: exchange_id,
          exchange: exchange,
          copy_at: copy_at,
          inputs: inputs,
          recorded_outputs:
            ApiActions.recorded_outputs(
              pipeline,
              exchange_id,
              user,
              tenant_id,
              Keyword.get(opts, :recorded_steps)
            ),
          parameters: parameters,
          copied_executions: []
        }

      executions ->
        %{
          exchange_id: exchange_id,
          exchange: exchange,
          copy_at: copy_at,
          inputs:
            executions
            |> PreviewInputs.of_executions(pipeline.id, pipeline.priority)
            |> PreviewInputs.with_states(tenant_id),
          recorded_outputs: ExchangeSnapshot.recorded_outputs(copy, pipeline),
          parameters:
            pipeline
            |> call_pipeline()
            |> PreviewInputs.parameters(executions)
            |> PreviewInputs.with_parameter_states(tenant_id),
          copied_executions: executions
        }
    end
  end

  # The exchange as `opts`' `exchange:` holds it already read (the flow
  # reads it with its executions), else read here.
  defp loaded_exchange(exchange_id, user, tenant_id, opts) do
    case Keyword.fetch(opts, :exchange) do
      {:ok, read} -> Preview.exchange_state(read, tenant_id)
      :error -> PreviewPanel.load_exchange(exchange_id, user, tenant_id)
    end
  end

  @doc """
  The pipeline's copy of its linked exchange (`linked_exchange_snapshot`)
  as an exchange to preview against (`ExchangeSnapshot.as_exchange/2`),
  with the time it was taken: `{{:ok, exchange}, at}`, or `{:gone, nil}`
  when the pipeline keeps no copy of `exchange_id`. For a linked exchange
  no longer stored, in the editor and the flow alike.
  """
  @spec linked_copy(String.t() | nil, String.t(), term(), String.t()) ::
          {{:ok, map()}, DateTime.t()} | {:gone, nil}
  def linked_copy(nil, _exchange_id, _user, _tenant_id), do: {:gone, nil}

  def linked_copy(pipeline_id, exchange_id, user, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline_id)
    |> Ash.Query.select([:linked_exchange_snapshot, :linked_exchange_snapshot_at])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok,
       %{
         linked_exchange_snapshot: %{"exchange_id" => ^exchange_id} = copy,
         linked_exchange_snapshot_at: at
       }} ->
        Logger.info(
          "Pipeline preview: exchange #{exchange_id} is gone; pipeline #{pipeline_id} " <>
            "previews against its copy from #{inspect(at)}"
        )

        {{:ok, ExchangeSnapshot.as_exchange(copy, tenant_id)}, at}

      {:ok, _no_copy} ->
        {:gone, nil}

      {:error, error} ->
        Logger.error(
          "Pipeline preview: failed to read pipeline #{pipeline_id}'s copy of exchange " <>
            "#{exchange_id}: #{inspect(error)}"
        )

        {:gone, nil}
    end
  end

  # The pipeline's copy, when it is of `exchange_id`; nil otherwise.
  defp stored_copy(nil, _exchange_id, _user, _tenant_id), do: nil

  defp stored_copy(pipeline_id, exchange_id, user, tenant_id) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline_id)
    |> Ash.Query.select([:linked_exchange_snapshot])
    |> Ash.read_one(actor: user, tenant: tenant_id)
    |> case do
      {:ok, %{linked_exchange_snapshot: %{"exchange_id" => ^exchange_id} = copy}} ->
        copy

      {:ok, _no_copy} ->
        nil

      {:error, error} ->
        Logger.error(
          "Pipeline preview: failed to read pipeline #{pipeline_id}'s copy of exchange " <>
            "#{exchange_id}: #{inspect(error)}"
        )

        nil
    end
  end

  # What `PreviewInputs.load_parameters/4` reads of the pipeline: its id,
  # its declared parameters, and its steps for the inputs they read when
  # it declares none (as the editor's `PreviewFields.call_preview_pipeline/1`).
  defp call_pipeline(pipeline),
    do: pipeline |> Map.take(Flow.keys()) |> Map.merge(Map.take(pipeline, [:id, :parameters]))

  @doc "The inputs of pipeline `pipeline_id` on the exchange (`PreviewInputs.load/5`)."
  @spec load_inputs(String.t(), String.t() | nil, integer() | nil, term(), String.t()) ::
          PreviewInputs.t()
  def load_inputs(exchange_id, pipeline_id, priority, user, tenant_id),
    do: PreviewInputs.load(exchange_id, pipeline_id, priority, user, tenant_id)

  @doc """
  What the steps of `pipeline` that reach outside recorded on the
  exchange, theirs and those of the pipelines they call
  (`ApiActions.recorded_outputs/4`; a pipeline another calls finds its
  calls under the Call step that ran it).
  """
  @spec load_recorded_outputs(map(), String.t(), term(), String.t()) :: map()
  def load_recorded_outputs(pipeline, exchange_id, user, tenant_id),
    do: ApiActions.recorded_outputs(pipeline, exchange_id, user, tenant_id)

  @doc """
  The options of a run (`Preview.run/3`'s): the sample, the input values
  (`PreviewInputs.values/2` with what the editor lets be typed over them,
  and its context and call), the outer pipelines with their variables,
  the marks and the recorded outputs.
  """
  @spec opts(PreviewInputs.t(), map(), map(), map() | nil) :: keyword()
  def opts(inputs, values, recorded_outputs, sample) do
    [
      sample: sample,
      inputs: values,
      outer: Map.get(inputs, :outer, []),
      outer_vars: Map.get(inputs, :outer_vars, %{}),
      marks: Map.get(inputs, :marks, %{}),
      recorded_outputs: recorded_outputs
    ]
  end

  @doc "The sample a large response body is cut to by default (`BodySample`)."
  @spec default_sample() :: %{max_items: pos_integer(), max_bytes: pos_integer()}
  def default_sample,
    do: %{max_items: BodySample.default_max_items(), max_bytes: BodySample.default_max_bytes()}

  @doc """
  The map a run takes, from a stored pipeline (a `Pipeline`) or a draft
  document in the stored shape (`Editing.Document.to_stored/1`), with
  `saved`, the pipeline as stored, for what a draft does not hold (its
  id, its priority, its saved step outputs), and whether it is private.
  """
  @spec pipeline(map(), map()) :: map()
  def pipeline(source, saved) do
    get = fn key -> Map.get(source, key, Map.get(source, Atom.to_string(key))) end
    saved_value = fn key -> Map.get(saved, key) end

    %{
      id: saved_value.(:id),
      name: get.(:name) || saved_value.(:name),
      tenant_id: saved_value.(:tenant_id),
      priority: saved_value.(:priority),
      host_pattern: get.(:host_pattern),
      conditions: List.wrap(get.(:conditions)),
      before: Flow.get(source, :before),
      implementation: Flow.get(source, :implementation),
      after: Flow.get(source, :after),
      on_error: Flow.get(source, :on_error),
      deadline_ms: get.(:deadline_ms),
      body_max_bytes: get.(:body_max_bytes),
      over_limit: get.(:over_limit),
      step_outputs: saved_value.(:step_outputs) || %{},
      parameters: get.(:parameters) || saved_value.(:parameters) || [],
      context: get.(:context) || saved_value.(:context) || [],
      # A private pipeline only a call runs, so the preview runs it as one
      # (`call_values/2`, `FlowInputs.run_values/3`).
      private:
        if(is_nil(get.(:private)), do: saved_value.(:private) == true, else: get.(:private))
    }
  end

  @doc """
  A dry run of `pipeline` (`pipeline/2`) against what `load/4` read, with
  the recorded inputs as they are, the context the wrappers recorded
  (`recorded_context/3`, typed by `declared_context`, their context
  declarations) and the default sample: the flow view's. A pipeline
  another calls runs as that call runs it (`call_values/2`).
  The result is masked for `user` (`PreviewPanel.run/5`).
  """
  @spec run(map(), t(), term(), String.t(), [map()]) :: PreviewPanel.state()
  def run(pipeline, setup, user, tenant_id, declared_context \\ []) do
    values =
      case call_values(Map.get(setup, :parameters, []), pipeline) do
        nil -> PreviewInputs.values(setup.inputs)
        call -> Map.put(PreviewInputs.values(setup.inputs), :call, call)
      end

    values =
      case setup.inputs
           |> recorded_context(user, tenant_id)
           |> unmask_context(raw_context(setup.inputs, tenant_id))
           |> context_values(declared_context) do
        context when map_size(context) == 0 -> values
        context -> Map.put(values, :context, context)
      end

    run_with(pipeline, setup, user, tenant_id, values, default_sample())
  end

  @doc """
  A dry run of `pipeline` against what `load/4` read, with the input
  `values` given (`Preview`'s `:inputs`: the recorded ones with what the
  flow view's Inputs typed over them, its context and call,
  `FlowInputs.run_values/3`) and `sample` (nil runs the whole body).
  `extra` goes to `Preview.run/3` as it is: the flow's `ignore_cache:`.
  """
  @spec run_with(map(), t(), term(), String.t(), map(), map() | nil, keyword()) ::
          PreviewPanel.state()
  def run_with(pipeline, setup, user, tenant_id, values, sample, extra \\ []) do
    opts = opts(setup.inputs, values, setup.recorded_outputs, sample) ++ extra
    # Each step's outcome shows what it changed (`Preview`'s `:trace_steps`).
    PreviewPanel.run(pipeline, setup.exchange, user, tenant_id, [{:trace_steps, true} | opts])
  end

  @doc """
  What a caller passes a pipeline previewed as a call (`Preview`'s
  `:inputs` `call`), or nil to run it as a pipeline: the parameter
  fields' values (`PreviewInputs.load_parameters/4`, the recorded Call
  step's, else the defaults), when the pipeline declares parameters (the
  editor's default for Run as a call) or the exchange recorded a call of
  it that passed some. Empty values are left out, as the editor leaves
  out an empty field. A private pipeline (`Pipelines.Private`) only a call
  runs, so it always runs as one.
  """
  @spec call_values([PreviewInputs.parameter()], map()) :: map() | nil
  def call_values(fields, pipeline) do
    declared? = (Map.get(pipeline, :parameters) || []) != []
    recorded? = Enum.any?(fields, &(&1.source == :recorded))

    if (fields != [] and (declared? or recorded?)) or Private.private?(pipeline) do
      fields
      |> Enum.map(fn field ->
        {field.name, if(is_nil(field.value), do: "", else: PreviewInputs.text(field.value))}
      end)
      |> Enum.reject(fn {_name, text} -> text == "" end)
      |> Map.new()
    end
  end

  @doc """
  The context the outer pipelines wrote on the exchange, as recorded
  (`PreviewInputs`' `way_in`, each step's `context`), name => text: a
  value recorded whole, not redacted and shown to `user` unmasked; any
  other is left out. The editor's Context rows start from it, and the
  flow view's dry run passes it (`context_values/2`).
  """
  @spec recorded_context(PreviewInputs.t(), term(), String.t()) :: %{String.t() => String.t()}
  def recorded_context(inputs, _user, tenant_id) do
    raw = raw_context(inputs, tenant_id)

    if raw == %{} do
      %{}
    else
      # Masked for every viewer: a masked value shows as its token, which
      # the run turns back into the recorded value (`unmask_context/2`).
      shown = StepVars.shown(raw, tenant_id, tenant_id)
      Map.new(raw, fn {name, text} -> {name, shown_text(Map.get(shown, name), text)} end)
    end
  end

  defp shown_text(shown, _text) when is_binary(shown), do: shown
  defp shown_text(_shown, text), do: text

  @doc """
  The context the outer pipelines wrote, as recorded (name => text): the
  values a run takes where the page shows a token. Never drawn: a cut
  value or one under a redacted name is left out.
  """
  @spec raw_context(PreviewInputs.t(), String.t()) :: %{String.t() => String.t()}
  def raw_context(inputs, tenant_id) do
    for pipeline <- Map.get(inputs, :way_in, []),
        step <- Map.get(pipeline, :steps, []),
        is_map(step),
        context = Map.get(step, :context) || Map.get(step, "context"),
        is_map(context),
        {name, value} <- context,
        name = to_string(name),
        not match?(%{"$cut" => true}, value),
        not redacted_name?(name, tenant_id),
        into: %{},
        do: {name, PreviewInputs.text(value)}
  end

  @doc """
  `values` (name => text, as a Context row holds it) with each value still
  the mask token put back to the recorded one (`raw_context/2`): a masked
  value left alone runs as recorded, as a masked header does.
  """
  @spec unmask_context(%{String.t() => term()}, %{String.t() => String.t()}) :: map()
  def unmask_context(values, raw) do
    Map.new(values, fn {name, value} ->
      if MaskedValue.token?(value) and Map.has_key?(raw, name),
        do: {name, Map.fetch!(raw, name)},
        else: {name, value}
    end)
  end

  defp redacted_name?(name, tenant_id) do
    probe = %{name => "probe"}
    Alternera.DataRedactor.redact_headers(probe, tenant_id) != probe
  end

  @doc """
  The context a run takes (`Preview`'s `:inputs` `context`) from the
  recorded one (`recorded_context/3`): each value converted to the type
  the wrapper declaring it gives it (`declared`, their context
  declarations), as recorded when it does not convert.
  """
  @spec context_values(%{String.t() => String.t()}, [map()]) :: map()
  def context_values(recorded, declared) do
    Map.new(recorded, fn {name, text} ->
      value =
        case ContextDeclarations.type_of(declared, name) do
          nil ->
            text

          type ->
            case ContextDeclarations.convert(text, type) do
              {:ok, value} -> value
              :error -> text
            end
        end

      {name, value}
    end)
  end

  @doc """
  The recorded variables a run begins with (`PreviewInputs`' `start`) and
  those the pipelines inside its Continue add (`inner`), as `user` may
  see them: `%{group, name, text, by, state}`, the text masked as the
  editor's Inputs block masks it (`StepVars.shown/4` with the marks).
  Read-only: the flow view lists them on its Request end.
  """
  @spec input_rows(PreviewInputs.t(), term(), String.t()) :: [map()]
  def input_rows(inputs, _user, tenant_id) do
    # Masked for every viewer, one who may see unmasked values too.
    scope = tenant_id
    marks = Map.get(inputs, :marks, %{})

    for group <- [:start, :inner], input <- Map.get(inputs, group, []) do
      text =
        %{input.name => input.value}
        |> StepVars.shown(tenant_id, scope, marks)
        |> Map.fetch!(input.name)

      %{group: group, name: input.name, text: text, by: Map.get(input, :by), state: input.state}
    end
  end

  @doc """
  The step outcomes of a run, every phase's, in the order they ran: the
  request head, the request body, the response head and the response
  body. A step that runs in more than one phase is listed once per phase.
  """
  @spec outcomes(map()) :: [map()]
  def outcomes(result) do
    response = Map.get(result, :response)
    bodies = Map.get(result, :bodies) || %{}

    List.wrap(Map.get(result, :request_outcomes)) ++
      body_outcomes(Map.get(bodies, :request)) ++
      if(is_map(response), do: List.wrap(Map.get(response, :outcomes)), else: []) ++
      body_outcomes(Map.get(bodies, :response))
  end

  defp body_outcomes(%{outcomes: outcomes}) when is_list(outcomes), do: outcomes
  defp body_outcomes(_body), do: []
end
