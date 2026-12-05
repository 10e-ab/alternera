defmodule Alternera.Pipelines.PreviewInputs do
  @moduledoc """
  The variables other pipelines gave a pipeline on a recorded exchange, for
  the editor's preview (`Pipelines.Preview`'s `:inputs`), which runs the
  pipeline on its own.

  A pipeline's variables are its own (spec 063 S3): no other pipeline's
  reach it, so of the two groups `start` is always empty and `inner`
  holds only what the pipelines inside a wrapper wrote to its inner
  parameters by the time the response came back through its Continue
  (below). Context the pipelines around it wrote comes in its own group
  (`Preview`'s `:inputs` `context`). The groups:

    * `start`: none (kept for the shape the editor reads);
    * `inner`: the inner parameter values, as names and the values they
      ended with, put in at the Continue, so an edit to the pipeline's own
      Before steps still shows in the preview.

  They come from the exchange's pipeline executions: each step that wrote a
  variable records the exchange's variables as they stood after it
  (`vars` on its summary entry and on the entries of its later phases,
  `Pipelines.StepVars`). The pipeline's place in the cascade is its own
  execution's `pipeline_order`; on an exchange it did not run on (the one
  it was made from), its priority among the pipelines that did. The
  record keeps a value redacted (`DataRedactor`) or cut short
  (`StepVars.cut/1`) as it was stored: such a value is listed with its
  state and never put in.

  The values the pipelines inside a wrapper wrote to its inner
  parameters (spec 059 FR-027, Q10) are held in the variables under a key
  no variable can have (`Location.outer_key/0`); they are never listed
  as a variable. In `inner` each is an input of its own,
  `outer.<name>`, carrying its name under `:outer`, and `values/2`
  puts it back under that key (typed over too); `start` leaves them out,
  as only the pipelines inside write them.

  A third list, `final`, is what this pipeline's variables ended with on
  the recording (its last snapshot; the others' are their own), with the
  inner parameter values the exchange ended with. The editor's Outputs block sets it
  beside what the preview ends with; it is never put in. The wrapper
  parameters' values are listed in it as in `inner`.

  `outer` are the pipelines placed before this one (outermost first), as
  stored now (the executions' `:pipeline`): the preview runs their
  response side after this pipeline's (`Preview`'s `:outer`), so the
  editor shows what they do on the way out.

  Each input in `start` and `inner` carries `by`, the name of the pipeline
  whose recorded step it ended with (nil for one deleted since), so the
  editor can say who set it.

  `outer_vars` are those pipelines' own variables as their request side
  left them (spec 063 S3), by pipeline id: each one's last request-side
  snapshot, without the inner parameter values, and without a value the
  record redacted or cut. The preview hands each pipeline its own on the
  way out, as traffic does, so a wrapper's After reads what its Before
  wrote.

  `way_in` is what the outer pipelines' request side did, as recorded:
  per pipeline, outermost first, its request-head step entries.

  `marks` are the header marks the executions' steps recorded
  (`StepVars.header_marks/1`): a variable a recorded step wrote from a
  response header is masked as that header wherever the editor shows it,
  in Inputs and Outputs alike.
  """

  require Ash.Query
  require Logger

  alias Alternera.DataRedactor
  alias Alternera.Pipelines.CallInputs
  alias Alternera.Pipelines.Declarations
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Pipelines.StepVars
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.TrafficQuery

  @type state :: :ok | :cut | :redacted
  @type input :: %{
          required(:name) => String.t(),
          required(:value) => term(),
          required(:state) => state(),
          optional(:outer) => String.t() | nil,
          optional(:by) => String.t() | nil
        }
  @type t :: %{
          start: [input()],
          inner: [input()],
          final: [input()],
          outer: [map()],
          way_in: [%{id: String.t(), name: String.t() | nil, steps: [map()]}],
          marks: %{String.t() => String.t()},
          outer_vars: %{String.t() => map()},
          ran?: boolean()
        }

  @empty %{
    start: [],
    inner: [],
    final: [],
    outer: [],
    outer_vars: %{},
    way_in: [],
    marks: %{},
    ran?: false
  }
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
  `load/5` and `load_parameters/4` on the same exchange with one read of
  its executions: `{inputs, parameters}` of the pipeline `pipeline_id`
  (priority `priority`) and of `pipeline` as `load_parameters/4` takes it.
  Each answers as its own function does, a failed read included (logged
  once).
  """
  @spec load_with_parameters(
          String.t() | nil,
          String.t() | nil,
          integer() | nil,
          map(),
          term(),
          String.t()
        ) :: {t(), [parameter()]}
  def load_with_parameters(nil, _pipeline_id, _priority, pipeline, _actor, _tenant_id),
    do: {@empty, parameters(pipeline, [])}

  def load_with_parameters(exchange_id, pipeline_id, priority, pipeline, actor, tenant_id) do
    case read_executions(exchange_id, actor, tenant_id) do
      {:ok, executions} ->
        inputs =
          if is_nil(pipeline_id),
            do: @empty,
            else: executions |> of_executions(pipeline_id, priority) |> with_states(tenant_id)

        {inputs, pipeline |> parameters(executions) |> with_parameter_states(tenant_id)}

      :error ->
        {@empty, parameters(pipeline, [])}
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
        for parameter <- parameters |> Declarations.normalize() |> Declarations.input_parameters() do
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

  # The inputs of the last Call step entry that called `pipeline_id`. A For
  # each's entry names it too, but holds only what its iterations share
  # (its summary counts `items`): each iteration's own entry, whose summary
  # says which `item`, has what the callee was really given.
  defp recorded_call_inputs(executions, pipeline_id) do
    executions
    |> Enum.flat_map(fn execution -> execution |> summary_steps() |> call_entries() end)
    |> Enum.filter(&(called(&1) == pipeline_id and not loop?(&1)))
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

  defp loop?(entry) do
    case field(entry, "summary") do
      %{} = summary -> field(summary, "items") != nil
      _none -> false
    end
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
    "items" => :items,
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
    # The pipelines the request went through: a called pipeline's row
    # (`PipelineExecution.called?/1`) ran inside its caller's step, not in
    # that way, and its writes are its caller's step's, already there.
    executions = PipelineExecution.matched(executions)
    {own, others} = Enum.split_with(executions, &own?(&1, pipeline_id))
    own_order = Enum.find_value(own, &order_of/1)

    # Today's place: the others by priority, ties by recorded order; this
    # pipeline by the priority the editor holds, after its ties when it
    # did not run.
    own_key = {priority || 0, own_order || :infinity}
    keyed = Enum.map(others, &{{priority_of(&1), order_of(&1) || :infinity}, &1})

    own_keys = MapSet.new(own, &execution_key/1)

    # Every pipeline's, this one's too: the last is what the exchange ended
    # with (`final`).
    all_writes = recorded_writes(own ++ others)
    writes = Enum.reject(all_writes, &MapSet.member?(own_keys, &1.execution))

    # Today's places as numbers (`time/1` reverses them on the response
    # side): numbers sort before `:infinity`, so a pipeline with no
    # recorded order goes after its ties.
    index =
      [own_key | Enum.map(keyed, &elem(&1, 0))] |> Enum.sort() |> Enum.with_index() |> Map.new()

    own_place = Map.fetch!(index, own_key)

    place =
      Map.new(keyed, fn {key, execution} -> {execution_key(execution), Map.fetch!(index, key)} end)

    outer? = fn write -> Map.fetch!(place, write.execution) < own_place end

    inner_writes = Enum.reject(writes, outer?)
    names = Map.new(executions, &{execution_key(&1), pipeline_name(&1)})

    # A pipeline's variables are its own (spec 063 S3, E9): none of the
    # others' reach it, so `start` is empty and `inner` holds only what the
    # pipelines inside wrote to this one's inner parameters.
    %{
      start: [],
      inner:
        inner_writes
        |> applied(place)
        |> inputs(writers(inner_writes, place, names))
        |> Enum.filter(&Map.has_key?(&1, :outer)),
      final: inputs(final_vars(all_writes, own_keys)),
      outer: outer_pipelines(keyed, index, own_place),
      outer_vars: outer_vars(keyed, index, own_place),
      way_in: way_in(keyed, index, own_place),
      # The summaries, not the executions: `header_marks/1` passes structs by.
      marks: executions |> Enum.map(&Map.get(&1, :summary)) |> StepVars.header_marks(),
      ran?: own != []
    }
  end

  # The pipelines placed before this one today, outermost first, each once,
  # as the executions loaded them; one deleted since (no pipeline) is left
  # out.
  defp outer_pipelines(keyed, index, own_place) do
    keyed
    |> outer_executions(index, own_place)
    |> Enum.map(&Map.get(&1, :pipeline))
    |> Enum.filter(&(is_map(&1) and Map.get(&1, :id) != nil))
    |> Enum.uniq_by(&to_string(Map.get(&1, :id)))
  end

  # Each outer pipeline's own variables as its request side left them: the
  # last request-side snapshot of its execution, in the order its steps ran
  # (`time/1`). The inner parameter values are left out: they ride the live
  # map (`Runner`'s `enter_vars/1`), not a pipeline's own scope.
  defp outer_vars(keyed, index, own_place) do
    outer_key = Location.outer_key()

    keyed
    |> outer_executions(index, own_place)
    |> Map.new(fn execution ->
      vars =
        execution
        |> snapshots(0)
        |> Enum.filter(&(&1.phase in [:request, :request_body]))
        |> Enum.sort_by(&time/1)
        |> List.last()
        |> case do
          %{vars: %{} = vars} -> Map.delete(vars, outer_key)
          nil -> %{}
        end

      {to_string(Map.get(execution, :pipeline_id)), vars}
    end)
    |> Map.reject(fn {_id, vars} -> vars == %{} end)
  end

  # The outer pipelines' request side as it was recorded, outermost first,
  # the order it runs in: each one's step entries of the request head
  # (`entry_phase/1`), as the executions view lists them.
  defp way_in(keyed, index, own_place) do
    keyed
    |> outer_executions(index, own_place)
    |> Enum.map(fn execution ->
      %{
        id: to_string(Map.get(execution, :pipeline_id)),
        name: pipeline_name(execution),
        steps: execution |> steps() |> Enum.filter(&(entry_phase(&1) == :request))
      }
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp outer_executions(keyed, index, own_place) do
    keyed
    |> Enum.map(fn {key, execution} -> {Map.fetch!(index, key), execution} end)
    |> Enum.filter(fn {place, _execution} -> place < own_place end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  # The variables the exchange ended with on the recording: the last
  # snapshot in the order the pipelines ran then (`recorded_writes/1`).
  # What this pipeline's variables ended with on the recording (spec 063
  # S3: the others' are their own), and the inner parameter values the
  # exchange ended with, under their key.
  defp final_vars(writes, own_keys) do
    outer_key = Location.outer_key()

    own =
      case writes |> Enum.filter(&MapSet.member?(own_keys, &1.execution)) |> List.last() do
        %{vars: %{} = vars} -> Map.delete(vars, outer_key)
        nil -> %{}
      end

    case List.last(writes) do
      %{vars: %{^outer_key => %{} = outer}} -> Map.put(own, outer_key, outer)
      _none -> own
    end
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
    |> in_todays_order(place)
    |> Enum.reduce(%{}, &Map.merge(&2, &1.written))
  end

  defp in_todays_order(writes, place),
    do: Enum.sort_by(writes, &time(%{&1 | rank: Map.fetch!(place, &1.execution)}))

  # Who set each input, as `applied/2` applies the writes: input name
  # (`outer.<name>` for an inner parameter's value) => the name of the
  # pipeline whose write it ended with.
  defp writers(writes, place, names) do
    outer_key = Location.outer_key()

    writes
    |> in_todays_order(place)
    |> Enum.reduce({%{}, %{}}, fn write, {by, wrapper} ->
      name = Map.get(names, write.execution)

      Enum.reduce(write.written, {by, wrapper}, fn
        {^outer_key, %{} = values}, {by, wrapper} ->
          changed = for {param, value} <- values, Map.get(wrapper, param) != value, do: param

          {Enum.reduce(changed, by, &Map.put(&2, "outer.#{&1}", name)),
           Map.merge(wrapper, values)}

        {variable, _value}, {by, wrapper} ->
          {Map.put(by, to_string(variable), name), wrapper}
      end)
    end)
    |> elem(0)
  end

  defp pipeline_name(execution) do
    case Map.get(execution, :pipeline) do
      %{name: name} when is_binary(name) -> name
      _none -> nil
    end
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

  # `by` (input name => pipeline name, `writers/3`) names who set each.
  defp inputs(vars, by \\ %{}) do
    {wrapper, vars} = Map.pop(vars, Location.outer_key())

    variables =
      vars
      |> Enum.map(fn {name, value} -> %{name: to_string(name), value: value, state: :ok} end)
      |> Enum.sort_by(& &1.name)

    (variables ++ wrapper_inputs(wrapper))
    |> Enum.map(&Map.put(&1, :by, Map.get(by, &1.name)))
  end

  # One input per value written to an inner parameter, `outer.<name>`;
  # all of them as one (`outer`, not put in) when the record cut them
  # short together.
  defp wrapper_inputs(nil), do: []

  defp wrapper_inputs(%{} = wrapper) do
    if cut?(wrapper) do
      [%{name: "outer", outer: nil, value: wrapper, state: :ok}]
    else
      wrapper
      |> Enum.map(fn {name, value} ->
        %{name: "outer.#{name}", outer: to_string(name), value: value, state: :ok}
      end)
      |> Enum.sort_by(& &1.name)
    end
  end

  defp wrapper_inputs(other) do
    Logger.warning(
      "PreviewInputs: the recorded inner parameter values are not a map: #{inspect(other, limit: 5)}"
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
    |> Map.put(:final, mark.(Map.get(inputs, :final, [])))
    |> Map.put(:outer_vars, usable_outer_vars(Map.get(inputs, :outer_vars, %{}), tenant_id))
  end

  @probe "probe"

  defp state(%{name: name, value: value} = input, tenant_id) do
    # An inner parameter's value is redacted as a variable of its own
    # name would be.
    name = Map.get(input, :outer) || name

    cond do
      cut?(value) -> :cut
      DataRedactor.redact_headers(%{name => @probe}, tenant_id) != %{name => @probe} -> :redacted
      true -> :ok
    end
  end

  # The outer pipelines' variables the preview may run with: a value the
  # record redacted or cut is left out, as an input in that state is.
  defp usable_outer_vars(outer_vars, tenant_id) do
    Map.new(outer_vars, fn {id, vars} ->
      usable =
        for {name, value} <- vars,
            state(%{name: name, value: value}, tenant_id) == :ok,
            into: %{},
            do: {name, value}

      {id, usable}
    end)
  end

  defp cut?(%{"$cut" => true}), do: true
  defp cut?(_value), do: false

  @doc """
  The variables to run with (`Preview`'s `:inputs`): the values whose state
  is `:ok`, by group, with `edits` (group => name => value) over them. A
  value written to an inner parameter (and an edit of its
  `outer.<name>`) goes back under `Location.outer_key/0`, by its own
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
      |> Enum.split_with(&is_binary(Map.get(&1, :outer)))

    by_label =
      for %{outer: name, name: label} when is_binary(name) <- list,
          into: %{},
          do: {label, name}

    {wrapper_edits, variable_edits} =
      Enum.split_with(edits, &Map.has_key?(by_label, elem(&1, 0)))

    values =
      variables
      |> Map.new(&{&1.name, &1.value})
      |> Map.merge(Map.new(variable_edits))

    outer_values =
      wrapper
      |> Map.new(&{&1.outer, &1.value})
      |> Map.merge(Map.new(wrapper_edits, fn {label, value} -> {by_label[label], value} end))

    if outer_values == %{},
      do: values,
      else: Map.put(values, Location.outer_key(), outer_values)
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
