defmodule ReactiveProxy.Pipelines.PreviewInputs do
  @moduledoc """
  The variables other pipelines gave a pipeline on a recorded exchange, for
  the editor's preview (`Pipelines.Preview`'s `:inputs`), which runs the
  pipeline on its own.

  A pipeline nested in a cascade reads what the others wrote: the outer
  pipelines' Before steps run first (a request id, a timestamp), and the
  inner ones run inside its Continue, so its After steps see what they
  wrote too (a dependency's health). The preview runs neither, so without
  these the pipeline's steps see no such variable. Two groups:

    * `start`: the variables as they stood when the pipeline began, written
      by the request side of the pipelines outside it;
    * `inner`: what the pipelines inside it added or changed by the time
      the response came back through its Continue, as names and the values
      they ended with. Only these are put in at the Continue, so an edit to
      the pipeline's own Before steps still shows in the preview.

  They come from the exchange's pipeline executions: each step that wrote a
  variable records the exchange's variables as they stood after it
  (`vars` on its summary entry and on the entries of its later phases,
  `Pipelines.StepVars`). The pipeline's place in the cascade is its own
  execution's `pipeline_order`; on an exchange it did not run on (the one
  it was made from), its priority among the pipelines that did. The
  record keeps a value redacted (`DataRedactor`) or cut short
  (`StepVars.cut/1`) as it was stored: such a value is listed with its
  state and never put in.

  The values the pipelines inside a wrapper wrote to its wrapper
  parameters (spec 059 FR-027, Q10) are held in the variables under a key
  no variable can have (`Location.wrapper_key/0`); they are never listed
  as a variable. In `inner` each is an input of its own,
  `wrapper.<name>`, carrying its name under `:wrapper`, and `values/2`
  puts it back under that key (typed over too); `start` leaves them out,
  as only the pipelines inside write them.
  """

  require Ash.Query
  require Logger

  alias ReactiveProxy.DataRedactor
  alias ReactiveProxy.Pipelines.CallInputs
  alias ReactiveProxy.Pipelines.Declarations
  alias ReactiveProxy.Pipelines.Flow
  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Proxy.TrafficQuery

  @type state :: :ok | :cut | :redacted
  @type input :: %{
          required(:name) => String.t(),
          required(:value) => term(),
          required(:state) => state(),
          optional(:wrapper) => String.t() | nil
        }
  @type t :: %{start: [input()], inner: [input()], ran?: boolean()}

  @empty %{start: [], inner: [], ran?: false}
  @wrapper Location.wrapper_key()
  # A step entry's later phases, which hold entries of their own.
  @phase_keys ~w(request_body response response_body)

  @doc "No inputs: a new pipeline, or an exchange with no executions."
  @spec none() :: t()
  def none, do: @empty

  @doc """
  The inputs of the pipeline `pipeline_id` (priority `priority`) on the
  exchange `exchange_id`, read as `actor` in `tenant_id`. `none/0` for a
  pipeline with no id, and when the executions cannot be read (logged).
  """
  @spec load(String.t() | nil, String.t() | nil, integer() | nil, term(), String.t()) :: t()
  def load(_exchange_id, nil, _priority, _actor, _tenant_id), do: @empty
  def load(nil, _pipeline_id, _priority, _actor, _tenant_id), do: @empty

  def load(exchange_id, pipeline_id, priority, actor, tenant_id) do
    case read_executions(exchange_id, actor, tenant_id) do
      {:ok, executions} ->
        executions
        |> of_executions(pipeline_id, priority)
        |> with_states(tenant_id)

      :error ->
        @empty
    end
  end

  # `pipeline_executions` is partitioned: the exchange's own id is the
  # floor, as an execution is written at or after its exchange.
  defp read_executions(exchange_id, actor, tenant_id) do
    query =
      PipelineExecution
      |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
      |> Ash.Query.filter(exchange_id == ^exchange_id)
      |> Ash.Query.load(:pipeline)

    case Ash.read(query, actor: actor, tenant: tenant_id) do
      {:ok, executions} ->
        {:ok, executions}

      {:error, error} ->
        Logger.error(
          "PreviewInputs: could not read the executions of exchange #{exchange_id}: " <>
            inspect(error)
        )

        :error
    end
  end

  @typedoc """
  A field of the preview of a pipeline another calls (spec 059 FR-009):
  a parameter, its value and where the value came from: `:recorded` (a
  call on the exchange passed it), `:default` (the declaration's), or
  `:none`.
  """
  @type parameter :: %{
          name: String.t(),
          value: term(),
          source: :recorded | :default | :none | :cut | :redacted,
          required?: boolean(),
          type: String.t(),
          description: String.t()
        }

  @doc """
  `parameters/2` for `pipeline` on the exchange `exchange_id`, read as
  `actor` in `tenant_id`; from the declaration alone without an exchange,
  or when the executions cannot be read (logged).
  """
  @spec load_parameters(String.t() | nil, map(), term(), String.t()) :: [parameter()]
  def load_parameters(nil, pipeline, _actor, _tenant_id), do: parameters(pipeline, [])

  def load_parameters(exchange_id, pipeline, actor, tenant_id) do
    case read_executions(exchange_id, actor, tenant_id) do
      {:ok, executions} -> pipeline |> parameters(executions) |> with_parameter_states(tenant_id)
      :error -> parameters(pipeline, [])
    end
  end

  @doc """
  The fields with a recorded value the record cut short or `tenant_id`
  redacts marked as such (`source` `:cut` or `:redacted`) and emptied: as
  the variables' are (`with_states/2`), such a value is never run, so the
  field starts empty and the parameter's default applies.
  """
  @spec with_parameter_states([parameter()], String.t() | nil) :: [parameter()]
  def with_parameter_states(fields, tenant_id) do
    Enum.map(fields, fn
      %{source: :recorded} = field ->
        case state(field, tenant_id) do
          :ok -> field
          state -> %{field | source: state, value: nil}
        end

      field ->
        field
    end)
  end

  @doc """
  The fields of the preview of `pipeline` when another calls it: one per
  declared parameter, in order, or, for a pipeline that declares nothing,
  a text field per input its steps read (`CallInputs.refs/1`). Each starts
  from what a recorded call to it on the exchange passed (the last Call
  step entry naming it, at any depth of `executions`' summaries, whose
  `inputs` hold the values after binding), else the parameter's default.
  """
  @spec parameters(map(), [map()]) :: [parameter()]
  def parameters(pipeline, executions) do
    recorded = recorded_call_inputs(executions, to_string(Map.get(pipeline, :id)))

    pipeline
    |> declared_fields()
    |> Enum.map(fn field ->
      {value, source} =
        cond do
          is_map(recorded) and Map.has_key?(recorded, field.name) ->
            {Map.get(recorded, field.name), :recorded}

          Map.has_key?(field, :default) ->
            {field.default, :default}

          true ->
            {nil, :none}
        end

      field |> Map.delete(:default) |> Map.merge(%{value: value, source: source})
    end)
  end

  defp declared_fields(pipeline) do
    case Map.get(pipeline, :parameters) || [] do
      [] ->
        pipeline
        |> Map.take(Flow.keys())
        |> CallInputs.refs()
        |> Enum.map(&%{name: &1, required?: false, type: "text", description: ""})

      parameters ->
        for parameter <- parameters |> Declarations.normalize() |> Declarations.call_parameters() do
          field = %{
            name: parameter["name"],
            required?: parameter["required"],
            type: parameter["type"],
            description: parameter["description"]
          }

          if Map.has_key?(parameter, "default"),
            do: Map.put(field, :default, parameter["default"]),
            else: field
        end
    end
  end

  # The inputs of the last Call step entry that called `pipeline_id`.
  defp recorded_call_inputs(executions, pipeline_id) do
    executions
    |> Enum.flat_map(fn execution -> execution |> summary_steps() |> call_entries() end)
    |> Enum.filter(&(called(&1) == pipeline_id))
    |> Enum.map(&field(&1, "inputs"))
    |> Enum.filter(&is_map/1)
    |> List.last()
  end

  defp summary_steps(execution) do
    case field(Map.get(execution, :summary) || %{}, "steps") do
      steps when is_list(steps) -> steps
      _none -> []
    end
  end

  # Every entry, a Call's nested `calls` and a later phase's entries too.
  defp call_entries(entries) when is_list(entries) do
    Enum.flat_map(entries, fn
      %{} = entry ->
        nested =
          ["calls" | @phase_keys]
          |> Enum.map(&field(entry, &1))
          |> Enum.flat_map(fn
            list when is_list(list) -> call_entries(list)
            %{} = phase -> call_entries([phase])
            _none -> []
          end)

        [entry | nested]

      _other ->
        []
    end)
  end

  defp called(entry) do
    case field(entry, "summary") do
      %{} = summary -> summary |> field("pipeline_id") |> then(&(&1 && to_string(&1)))
      _none -> nil
    end
  end

  # A stored summary has string keys, one built in memory atoms.
  @field_atoms %{
    "steps" => :steps,
    "summary" => :summary,
    "calls" => :calls,
    "inputs" => :inputs,
    "pipeline_id" => :pipeline_id,
    "request_body" => :request_body,
    "response" => :response,
    "response_body" => :response_body
  }

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Map.fetch!(@field_atoms, key))
    end
  end

  @doc """
  The inputs of `pipeline_id` from `executions` (one exchange's, any
  order), with every value's state `:ok`; `load/5` then marks what the
  record redacted or cut. `priority` is the pipeline's priority as the
  editor holds it.

  The pipelines are placed as they would run now: by their current
  priority, ties by the order recorded, so a pipeline whose priority
  changed since the exchange gets what it would see today. Each record is
  the whole set of variables after a step, taken in the order they ran
  then, so what a step wrote is its record against the one before it in
  recorded time; the inputs are those writes, applied in today's order.
  """
  @spec of_executions([map()], String.t(), integer() | nil) :: t()
  def of_executions(executions, pipeline_id, priority) do
    pipeline_id = to_string(pipeline_id)
    {own, others} = Enum.split_with(executions, &own?(&1, pipeline_id))
    own_order = Enum.find_value(own, &order_of/1)

    # Today's place: the others by priority, ties by recorded order; this
    # pipeline by the priority the editor holds, after its ties when it
    # did not run.
    own_key = {priority || 0, own_order || :infinity}
    keyed = Enum.map(others, &{{priority_of(&1), order_of(&1) || :infinity}, &1})

    own_keys = MapSet.new(own, &execution_key/1)

    writes =
      (own ++ others)
      |> recorded_writes()
      |> Enum.reject(&MapSet.member?(own_keys, &1.execution))

    # Today's places as numbers (`time/1` reverses them on the response
    # side): numbers sort before `:infinity`, so a pipeline with no
    # recorded order goes after its ties.
    index =
      [own_key | Enum.map(keyed, &elem(&1, 0))] |> Enum.sort() |> Enum.with_index() |> Map.new()

    own_place = Map.fetch!(index, own_key)

    place =
      Map.new(keyed, fn {key, execution} -> {execution_key(execution), Map.fetch!(index, key)} end)

    outer? = fn write -> Map.fetch!(place, write.execution) < own_place end

    start =
      writes
      |> Enum.filter(&(outer?.(&1) and &1.phase in [:request, :request_body]))
      |> applied(place)

    inner =
      writes
      |> Enum.reject(outer?)
      |> applied(place)

    start = Location.with_legacy_wrapper_key(start)
    inner = Location.with_legacy_wrapper_key(inner)
    %{start: inputs(Map.delete(start, @wrapper)), inner: inputs(inner), ran?: own != []}
  end

  # Every snapshot of the exchange, in the order it was recorded, as what
  # its step wrote: its variables against the snapshot before it.
  defp recorded_writes(executions) do
    executions
    |> Enum.flat_map(fn execution ->
      rank = order_of(execution) || priority_of(execution)

      execution
      |> snapshots(rank)
      |> Enum.map(&Map.put(&1, :execution, execution_key(execution)))
    end)
    |> Enum.sort_by(&time/1)
    |> Enum.map_reduce(%{}, fn snapshot, before ->
      written =
        for {name, value} <- snapshot.vars,
            Map.get(before, name) != value,
            into: %{},
            do: {name, value}

      {Map.put(snapshot, :written, written), snapshot.vars}
    end)
    |> elem(0)
  end

  # The writes applied in today's order (`time/1` with each pipeline's
  # place now): the value a later write gave wins.
  defp applied(writes, place) do
    writes
    |> Enum.sort_by(&time(%{&1 | rank: Map.fetch!(place, &1.execution)}))
    |> Enum.reduce(%{}, &Map.merge(&2, &1.written))
  end

  defp execution_key(execution),
    do: {to_string(Map.get(execution, :pipeline_id)), Map.get(execution, :id)}

  @phase_rank %{request: 0, request_body: 1, response: 2, response_body: 3}

  defp time(%{phase: phase, rank: rank, step: step}) do
    order = if phase in [:response, :response_body], do: -rank, else: rank
    {Map.fetch!(@phase_rank, phase), order, step}
  end

  # Every variables snapshot an execution's step entries record, with the
  # phase it was taken after.
  defp snapshots(execution, rank) do
    execution
    |> steps()
    |> Enum.with_index()
    |> Enum.flat_map(fn {entry, step} ->
      own =
        case detail(entry, :vars) do
          %{} = vars -> [%{phase: entry_phase(entry), rank: rank, step: step, vars: vars}]
          _none -> []
        end

      later =
        for phase <- [:response, :request_body, :response_body],
            %{} = sub <- [detail(entry, phase)],
            %{} = vars <- [detail(sub, :vars)],
            do: %{phase: phase, rank: rank, step: step, vars: vars}

      own ++ later
    end)
  end

  # The phase a step entry's own record was taken in: its side's head.
  defp entry_phase(entry) do
    case to_string(detail(entry, :side)) do
      "response" -> :response
      _request -> if response_section?(detail(entry, :path)), do: :response, else: :request
    end
  end

  defp response_section?(path) when is_binary(path),
    do: String.starts_with?(path, "after/") or String.starts_with?(path, "on_send/")

  defp response_section?(_path), do: false

  defp inputs(vars) do
    {wrapper, vars} = Map.pop(vars, @wrapper)

    variables =
      vars
      |> Enum.map(fn {name, value} -> %{name: to_string(name), value: value, state: :ok} end)
      |> Enum.sort_by(& &1.name)

    variables ++ wrapper_inputs(wrapper)
  end

  # One input per value written to a wrapper parameter, `wrapper.<name>`;
  # all of them as one (`wrapper`, not put in) when the record cut them
  # short together.
  defp wrapper_inputs(nil), do: []

  defp wrapper_inputs(%{} = wrapper) do
    if cut?(wrapper) do
      [%{name: "wrapper", wrapper: nil, value: wrapper, state: :ok}]
    else
      wrapper
      |> Enum.map(fn {name, value} ->
        %{name: "wrapper.#{name}", wrapper: to_string(name), value: value, state: :ok}
      end)
      |> Enum.sort_by(& &1.name)
    end
  end

  defp wrapper_inputs(other) do
    Logger.warning(
      "PreviewInputs: the recorded wrapper parameter values are not a map: #{inspect(other, limit: 5)}"
    )

    []
  end

  @doc """
  `inputs` with each value's state for `tenant_id`: `:redacted` for a
  name the tenant's recording redacts (the record holds the redaction, not
  the value), `:cut` for a value the record cut short.
  """
  @spec with_states(t(), String.t() | nil) :: t()
  def with_states(inputs, tenant_id) do
    mark = fn list -> Enum.map(list, &Map.put(&1, :state, state(&1, tenant_id))) end
    %{inputs | start: mark.(inputs.start), inner: mark.(inputs.inner)}
  end

  @probe "probe"

  defp state(%{name: name, value: value} = input, tenant_id) do
    # A wrapper parameter's value is redacted as a variable of its own
    # name would be.
    name = Map.get(input, :wrapper) || name

    cond do
      cut?(value) -> :cut
      DataRedactor.redact_headers(%{name => @probe}, tenant_id) != %{name => @probe} -> :redacted
      true -> :ok
    end
  end

  defp cut?(%{"$cut" => true}), do: true
  defp cut?(_value), do: false

  @doc """
  The variables to run with (`Preview`'s `:inputs`): the values whose state
  is `:ok`, by group, with `edits` (group => name => value) over them. A
  value written to a wrapper parameter (and an edit of its
  `wrapper.<name>`) goes back under `Location.wrapper_key/0`, by its own
  name.
  """
  @spec values(t(), map()) :: %{start: map(), inner: map()}
  def values(inputs, edits \\ %{}) do
    %{
      start: group_values(inputs.start, Map.get(edits, :start, %{})),
      inner: group_values(inputs.inner, Map.get(edits, :inner, %{}))
    }
  end

  defp group_values(list, edits) do
    {wrapper, variables} =
      list
      |> Enum.filter(&(&1.state == :ok))
      |> Enum.split_with(&is_binary(Map.get(&1, :wrapper)))

    by_label =
      for %{wrapper: name, name: label} when is_binary(name) <- list,
          into: %{},
          do: {label, name}

    {wrapper_edits, variable_edits} =
      Enum.split_with(edits, &Map.has_key?(by_label, elem(&1, 0)))

    values =
      variables
      |> Map.new(&{&1.name, &1.value})
      |> Map.merge(Map.new(variable_edits))

    wrapper_values =
      wrapper
      |> Map.new(&{&1.wrapper, &1.value})
      |> Map.merge(Map.new(wrapper_edits, fn {label, value} -> {by_label[label], value} end))

    if wrapper_values == %{},
      do: values,
      else: Map.put(values, @wrapper, wrapper_values)
  end

  @doc "A value as the editor shows and edits it: a string as it is, anything else as JSON."
  @spec text(term()) :: String.t()
  def text(value) when is_binary(value), do: value
  def text(value), do: Jason.encode!(value)

  @doc """
  An edited value read back the way `text/1` wrote it: a string stays a
  string when the recorded value was one; anything else is JSON.
  `{:ok, value}` or `:error` for text that is not JSON.
  """
  @spec parse(String.t(), term()) :: {:ok, term()} | :error
  def parse(text, recorded) when is_binary(recorded), do: {:ok, text}

  def parse(text, _recorded) do
    case Jason.decode(text) do
      {:ok, value} -> {:ok, value}
      {:error, _reason} -> :error
    end
  end

  # -- reading an execution -----------------------------------------------------

  defp own?(execution, pipeline_id),
    do: to_string(Map.get(execution, :pipeline_id)) == pipeline_id

  defp order_of(execution) do
    case summary_value(execution, :pipeline_order) do
      order when is_integer(order) -> order
      _none -> nil
    end
  end

  defp priority_of(execution) do
    case Map.get(execution, :pipeline) do
      %{priority: priority} when is_integer(priority) -> priority
      _none -> 0
    end
  end

  defp steps(execution) do
    case summary_value(execution, :steps) do
      steps when is_list(steps) -> Enum.filter(steps, &is_map/1)
      _none -> []
    end
  end

  defp summary_value(execution, key) do
    case Map.get(execution, :summary) do
      %{} = summary -> detail(summary, key)
      _none -> nil
    end
  end

  defp detail(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
end
