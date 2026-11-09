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
  context names (`:context`, `${context.<name>}`). `steps/1` adds the outputs of the steps before
  this one (`steps_before`, `%{id, outputs}`), a keyed output's known
  keys each as a reference of its own. Names only, never values.

  `${error.…}` is not offered: whether the step sits in a catch is not
  known here. The field still takes it typed.
  """

  @facts [
    {"method", "The request's method, such as GET"},
    {"path", "The request's path"},
    {"client_ip", "The client's IP address"},
    {"request_id", "The exchange's request id"},
    {"timestamp", "When the request arrived"},
    {"allowed_methods", "The methods the request's path is answered with"}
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
      Enum.map(names.(:context), &entry("context.#{&1}", "Context value"))
  end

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
