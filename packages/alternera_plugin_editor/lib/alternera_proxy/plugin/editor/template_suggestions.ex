defmodule AlterneraProxy.Plugin.Editor.TemplateSuggestions do
  @moduledoc """
  The `${…}` references a template field suggests (`SuggestInput` in
  `"template"` mode): the references `Plugin.Template` resolves that this
  step is known to have, each with a line saying what it reads.

  `base/1` is what the pipeline knows (`name_hints`, as `LocationPicker`
  takes them): the request facts, the pipeline's path template parameters
  (`:path`, `${path.<name>}`), its own input parameters (`:input`,
  `${input.<name>}`), the variables its steps write (`:vars`,
  `${var.<name>}`) and its declared
  context names (`:context`, `${context.<name>}`), then the fields of
  the signed-in caller (`${caller.<field>}`, `Plugin.Variables`), offered
  everywhere since any pipeline may be reached by a caller who signed in
  (a proxy user at either door, a token at a reverse site) and each reads
  as nothing for one who did not. The fields of the error being handled
  (`${error.<field>}`) come only when `name_hints` has `:error`, which the
  pipeline editor puts there for a step inside a Try's catch or On error,
  where the error is set. `steps/1` adds the outputs of the steps before
  this one (`steps_before`, `%{id, outputs}`), a keyed output's known
  keys each as a reference of its own. Names only, never values.

  `for_step/1` is what a step editor calls: the JSON for its template
  fields from its own `name_hints` and `steps_before`.
  """

  @facts [
    {"method", "The request's method, such as GET"},
    {"path", "The request's path"},
    {"client_ip", "The client's IP address"},
    {"request_id", "The exchange's request id"},
    {"timestamp", "When the request arrived"},
    {"allowed_methods", "The methods the request's path is answered with"}
  ]

  # `${caller.<field>}`: the fields `Plugin.Variables` gives a caller.
  @caller [
    {"key", "The signed-in caller's key: user:<id> or subject:<issuer>:<subject>"},
    {"id", "The signed-in caller's proxy user id"},
    {"name", "The signed-in caller's display name"},
    {"method", "How the caller signed in, such as api_key or jwt"},
    {"subject", "The caller's token subject"},
    {"issuer", "The caller's token issuer"},
    {"groups", "The caller's groups, joined with a comma"},
    {"scopes", "The caller's token scopes, joined with a comma"}
  ]

  # `${error.<field>}`, as `Plugin.Template`'s `error_fields` lists them;
  # `outputs` takes a name after it, so it is not offered bare.
  @error [
    {"type", "The handled error's type, such as upstream_error"},
    {"message", "The handled error's message"},
    {"status", "The status the handled error answers with"},
    {"step_id", "The id of the step that failed"},
    {"target", "What the handled error is about, such as a field"},
    {"attempt", "The attempt the failed step was on"},
    {"answer", "The default answer to the handled error; a path may follow"},
    {"response", "The failed step's response; a path may follow"},
    {"request", "The failed step's request; a path may follow"},
    {"step", "The failed step; a path may follow"},
    {"cause", "The error an On error was handling when it failed itself"}
  ]

  # `value` is what the hook filters on and completes to `${value}`; the
  # label shows the reference as it is written.
  @type entry :: %{value: String.t(), label: String.t(), description: String.t()}

  @doc "The request facts and what `name_hints` names, as suggestion entries."
  @spec base(map() | nil) :: [entry()]
  def base(name_hints) do
    names = fn key -> (name_hints || %{}) |> Map.get(key, []) |> Enum.map(&name/1) end

    Enum.map(@facts, fn {value, description} -> entry(value, description) end) ++
      Enum.map(names.(:input), &entry("input.#{&1}", "Input of this pipeline")) ++
      Enum.map(names.(:vars), &entry("var.#{&1}", "Variable a step sets")) ++
      Enum.map(names.(:path), &entry("path.#{&1}", "Parameter of the path template")) ++
      Enum.map(names.(:context), &entry("context.#{&1}", "Context value")) ++
      error(name_hints) ++
      Enum.map(@caller, fn {field, description} -> entry("caller.#{field}", description) end)
  end

  # The error's fields, for a step that runs while an error is handled.
  defp error(%{error: fields}) when is_list(fields) do
    known = MapSet.new(fields, &name/1)

    for {field, description} <- @error,
        MapSet.member?(known, field),
        do: entry("error.#{field}", description)
  end

  defp error(_name_hints), do: []

  @doc """
  The `${…}` references a step editor's template fields offer, as the JSON
  `SuggestInput` reads: `step_entries/1` of its assigns. `literals` come
  first (`json/2`).
  """
  @spec for_step(map(), [map()] | nil) :: String.t() | nil
  def for_step(assigns, literals \\ []), do: json(literals, step_entries(assigns))

  @doc """
  `base/1` of a step editor's `name_hints` and the outputs of its
  `steps_before`, both props of the editor contract: worked out once in a
  render and shared by its fields through `json/2`.
  """
  @spec step_entries(map()) :: [entry()]
  def step_entries(assigns),
    do: base(Map.get(assigns, :name_hints)) ++ steps(Map.get(assigns, :steps_before))

  @doc """
  `entries` as the JSON `SuggestInput` reads, nil when there are none,
  after `literals`: whole values the field may hold as they are (a
  header's typical values, `%{value, description}`), marked
  `literal: true`.
  """
  @spec json([map()] | nil, [entry()]) :: String.t() | nil
  def json(literals, entries) do
    case Enum.map(literals || [], &Map.put(&1, :literal, true)) ++ entries do
      [] -> nil
      all -> Jason.encode!(all)
    end
  end

  @doc "The error fields a step handling an error is told of, for `name_hints`' `:error`."
  @spec error_hints() :: [{String.t(), nil}]
  def error_hints, do: Enum.map(@error, fn {field, _description} -> {field, nil} end)

  @doc "The outputs of the steps before, as suggestion entries."
  @spec steps([map()] | nil) :: [entry()]
  def steps(steps_before) do
    for %{id: id, outputs: outputs} <- steps_before || [],
        output <- outputs,
        reference <- references(id, output) do
      reference
    end
  end

  @doc """
  The constants a field of a parameter of `type` suggests before the
  references, each written as it is (`literal: true`): `true` and `false`
  for a boolean, none for another type.
  """
  @spec literals(String.t() | nil) :: [map()]
  def literals("boolean"),
    do: [
      %{value: "true", label: "true", description: "Boolean true", literal: true},
      %{value: "false", label: "false", description: "Boolean false", literal: true}
    ]

  def literals(_type), do: []

  @doc """
  `base` and the steps' entries as the JSON `SuggestInput` reads, or nil
  when there are none; `literals` (`literals/1`) come first.
  """
  @spec encode([entry()] | nil, [map()] | nil, [map()]) :: String.t() | nil
  def encode(base, steps_before, literals \\ []) do
    case literals ++ (base || []) ++ steps(steps_before) do
      [] -> nil
      entries -> Jason.encode!(entries)
    end
  end

  defp references(id, output) do
    reference = "steps.#{id}.#{output.name}"
    label = "Output of step #{id}: #{output.label}"
    keys = if Map.get(output, :keyed?), do: Map.get(output, :keys) || [], else: []

    [entry(reference, label) | Enum.map(keys, &entry("#{reference}.#{&1}", label))]
  end

  defp entry(value, description),
    do: %{value: value, label: "${#{value}}", description: description}

  defp name({name, _value}), do: name
  defp name(name) when is_binary(name), do: name
end
