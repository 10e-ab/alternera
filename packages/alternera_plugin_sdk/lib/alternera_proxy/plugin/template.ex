defmodule AlterneraProxy.Plugin.Template do
  @moduledoc """
  Resolves a template a step's settings hold (a Respond body or header,
  a Fail message) against the exchange view (`Plugin.Location.view/0`),
  the way a Rewrite value is resolved (`Plugin.Variables.resolve/2`):
  `${var.<name>}` from the view's variables (`${var.<name>.<path>}` a value inside one), `${error.<name>}` from the
  error a catch or On error handles, `${steps.<id>.<output>}` from the
  view's step outputs (`Plugin.StepOutputs`, with an optional key or
  path after it), `${input.<name>}` from the inputs of the call the
  pipeline runs in (`Pipelines.CallInputs`), and the request's `${method}`,
  `${path}`, `${client_ip}`, `${request_id}` and `${timestamp}`, a value
  of the pipeline's path template, `${path.<name>}` (`Pipelines.PathParams`),
  and
  `${allowed_methods}` (`Pipelines.AllowedMethods`); and
  the tenant's variables, `{{NAME}}` and `{{secret.NAME}}`, from the view's
  `tenant_vars` (`Pipelines.TenantVars`), which the runner puts on the view
  of a step that references one.

  A secret reference is checked and left as written: the value goes in
  where the request leaves the proxy (`Pipelines.WireSecrets`). Options:
  `allow_secret?: false` refuses a secret reference (a template whose
  result goes to the client or into an error). A reference that does not
  resolve raises `Plugin.UnresolvedVariableError`.

  A `${…}` the resolver does not know is left as written, so a typo
  (`${vars.x}` for `${var.x}`) would reach the wire as text. `check/1`
  finds those, with the reference it most likely meant, for the save to
  refuse in the texts a plugin's `exchange_templates/1` lists.
  """

  alias AlterneraProxy.Plugin.Variables

  # What `Variables.resolve/2` substitutes: whole names, and the prefixes
  # of names with a part after a dot.
  @facts ~w(method path client_ip request_id timestamp allowed_methods)
  @namespaces ~w(var error steps input context path client_cert caller)
  # The fields `${error.…}` takes, as `Variables` substitutes them; the
  # other namespaces take names that only the pipeline knows.
  @error_fields ~w(type message step_id status target attempt outputs step request response cause answer)
  @reference ~r/\$\{([^}]*)\}/
  # Likely slips, by what they meant: the request facts written as fields
  # of `request`, and the plurals and long forms of the namespaces.
  @slips %{
    "vars" => "var",
    "variable" => "var",
    "variables" => "var",
    "step" => "steps",
    "inputs" => "input",
    "errors" => "error",
    "err" => "error",
    "ctx" => "context"
  }

  @doc "The template resolved against `view`; a template without `${` or `{{` comes back as it is."
  @spec resolve(String.t(), map(), keyword()) :: String.t()
  def resolve(template, view, opts \\ []) when is_binary(template) do
    # Text with no `${` and no `{{` resolves as itself, with no data built.
    if literal?(template), do: template, else: resolve_data(template, view, opts)
  end

  # A byte scan: `:binary.match/2` builds its matcher on every call, which
  # costs more than the scan.
  defp literal?(<<"${", _rest::binary>>), do: false
  defp literal?(<<"{{", _rest::binary>>), do: false
  defp literal?(<<_c, rest::binary>>), do: literal?(rest)
  defp literal?(<<>>), do: true

  defp resolve_data(template, view, opts) do
    data =
      (Map.get(view, :request) || %{})
      |> Map.put(:pipeline_vars, Map.get(view, :vars) || %{})
      |> Map.put(:pipeline_error, Map.get(view, :error))
      |> Map.put(:pipeline_steps, Map.get(view, :steps))
      |> Map.put(:pipeline_input, Map.get(view, :input))
      |> Map.put(:pipeline_context, Map.get(view, :context))
      |> Map.put(:tenant_vars, Map.get(view, :tenant_vars))
      |> Map.put(:allow_secret?, Keyword.get(opts, :allow_secret?, true))

    Variables.resolve(template, data)
  end

  @doc """
  `:ok`, or `{:error, message}` naming the first `${…}` in `text` that no
  template resolves, with the reference it most likely meant when there is
  one. A reference is judged by its name or namespace; of `${error.…}` by
  its field too, since the other namespaces take names only the pipeline
  knows. A `{{…}}` tenant variable is not looked at: it is checked where it
  resolves.
  """
  @spec check(String.t()) :: :ok | {:error, String.t()}
  def check(text) when is_binary(text) do
    case :binary.match(text, "${") do
      :nomatch ->
        :ok

      _found ->
        @reference
        |> Regex.scan(text, capture: :all_but_first)
        |> Enum.find_value(:ok, fn [inner] -> unknown(inner) end)
    end
  end

  def check(_value), do: :ok

  @doc """
  The names a template takes whole, the prefixes it takes before a dot,
  and the fields of `${error.…}`.
  """
  @spec vocabulary() :: %{
          facts: [String.t()],
          namespaces: [String.t()],
          error_fields: [String.t()]
        }
  def vocabulary, do: %{facts: @facts, namespaces: @namespaces, error_fields: @error_fields}

  defp unknown(inner) do
    {head, rest} =
      case String.split(inner, ".", parts: 2) do
        [head, rest] -> {head, rest}
        [head] -> {head, nil}
      end

    if known?(head, rest), do: nil, else: {:error, message(inner, meant(head, rest))}
  end

  defp known?(head, nil), do: head in @facts
  defp known?("error", rest), do: error_field(rest) in @error_fields
  defp known?(head, _rest), do: head in @namespaces

  defp error_field(rest), do: rest |> String.split(".", parts: 2) |> hd()

  defp meant("request", rest) when rest in @facts, do: "${#{rest}}"

  defp meant("error", rest) do
    field = error_field(rest)

    case closest(field, @error_fields) do
      nil -> nil
      known -> "${error.#{known}#{String.replace_prefix(rest, field, "")}}"
    end
  end

  defp meant(head, nil) when is_map_key(@slips, head), do: nil

  defp meant(head, rest) when is_map_key(@slips, head) and is_binary(rest),
    do: "${#{@slips[head]}.#{rest}}"

  defp meant(head, nil) do
    case closest(head, @facts) do
      nil -> nil
      fact -> "${#{fact}}"
    end
  end

  defp meant(head, rest) do
    case closest(head, @namespaces) do
      nil -> nil
      namespace -> "${#{namespace}.#{rest}}"
    end
  end

  defp closest(word, names) do
    name = Enum.max_by(names, &String.jaro_distance(word, &1))
    if String.jaro_distance(word, name) >= 0.85, do: name
  end

  defp message(inner, nil) do
    "${#{inner}} is not a reference a template knows: " <>
      "it takes #{Enum.map_join(@namespaces, ", ", &"${#{&1}.…}")} " <>
      "and #{Enum.map_join(@facts, ", ", &"${#{&1}}")}"
  end

  defp message(inner, meant), do: "${#{inner}} is not a reference: did you mean #{meant}?"
end
